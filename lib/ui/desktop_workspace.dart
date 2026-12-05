import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:math' show Random;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/model/app_settings.dart';
import '../core/model/config_summary.dart';
import '../core/model/profile.dart';
import '../core/parse/subscription.dart';
import '../core/yaml/yaml_doc.dart';
import '../data/app_prefs.dart';
import '../data/profile_store.dart';
import '../runtime/runtime_config.dart';
import '../runtime/runtime_controller.dart';
import '../runtime/windows_connections.dart';
import '../runtime/windows_kernel.dart';
import '../state/settings_state.dart';
import 'desktop_commands.dart';
import 'desktop_connections.dart';
import 'desktop_overview.dart';
import 'desktop_profiles.dart';
import 'desktop_tools.dart';
import 'desktop_window.dart';
import 'editor_page.dart';
import 'home_page.dart';
import 'motion.dart';
import 'startup_issues_dialog.dart';
import 'theme.dart';
import 'widgets.dart';
import 'widgets/app_ink.dart';
import 'widgets/delete_confirm.dart';
import 'widgets/runtime_status.dart';
import 'widgets/text_input_dialog.dart';

/// 桌面工作区，配置可在同一窗口选用和编辑。
class DesktopWorkspace extends StatefulWidget {
  const DesktopWorkspace({super.key, required this.store});

  final ProfileStore store;

  @override
  State<DesktopWorkspace> createState() => _DesktopWorkspaceState();
}

enum _DesktopPage {
  overview(Icons.space_dashboard_outlined, '概览', LogicalKeyboardKey.digit1),
  profiles(Icons.folder_outlined, '配置库', LogicalKeyboardKey.digit2),
  connections(Icons.swap_vert_rounded, '连接', LogicalKeyboardKey.digit3),
  tools(Icons.terminal_outlined, '诊断', LogicalKeyboardKey.digit4),
  edit(Icons.edit_outlined, '编辑', null);

  const _DesktopPage(this.icon, this.label, this.key);

  final IconData icon;
  final String label;
  final LogicalKeyboardKey? key;
}

class _DesktopWorkspaceState extends State<DesktopWorkspace>
    with SingleTickerProviderStateMixin {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _connectionSearchFocus = FocusNode();
  final _logSearchFocus = FocusNode();
  var _editor = GlobalKey<EditorPageState>();
  late final AppLifecycleListener _lifecycle;
  late final RuntimeController _runtime;
  late final WindowsConnectionMonitor _connections;
  late final AnimationController _pageMotion;
  late final Animation<double> _pageFade;
  late final Animation<Offset> _pageSlide;
  AppPrefs? _prefs;
  SettingsState? _activeSettings;
  static final _emptyDoc = YamlDoc.parse('proxies: []');
  Profile _activeProfile = Profile.from(_emptyDoc);
  String _appVersion = '';
  _DesktopPage _page = _DesktopPage.overview;
  List<StoredProfile> _profiles = const [];
  Map<String, DesktopProfileInfo> _profileInfo = const {};
  String? _current;
  String? _switchingFile;
  String? _inspectProcess;
  RuntimePhase _phase = RuntimePhase.idle;
  String? _error;
  bool _loading = true;
  bool _busy = false;
  bool _speedTesting = false;
  bool _coreChanging = false;
  bool _admin = false;
  bool _commandsOpen = false;

  bool get _runtimeLocked => _speedTesting || _coreChanging;

  String get _activeStatus => _speedTesting
      ? '测速中'
      : switch (_phase) {
          RuntimePhase.running => '运行中',
          RuntimePhase.starting => '启动中',
          RuntimePhase.stopping => '停止中',
          RuntimePhase.error => '启动失败',
          RuntimePhase.idle => '当前选用',
        };

  String get _kernelStatus => _speedTesting
      ? '测速中'
      : switch (_phase) {
          RuntimePhase.idle => '内核待机',
          RuntimePhase.starting => '内核启动中',
          RuntimePhase.running => '内核运行中',
          RuntimePhase.stopping => '内核停止中',
          RuntimePhase.error => '内核异常',
        };

  String? get _tunStack {
    final stack = _prefs?.windowsTunStack;
    return RuntimeConfig.tunStacks.contains(stack) ? stack : null;
  }

  @override
  void initState() {
    super.initState();
    _pageMotion = AnimationController(vsync: this, value: 1);
    final enter = _pageMotion.drive(CurveTween(curve: Motion.normal.enter));
    _pageFade = enter.drive(Tween(begin: 0.68, end: 1));
    _pageSlide = enter.drive(
      Tween(begin: const Offset(0, 0.01), end: Offset.zero),
    );
    final random = Random.secure();
    _runtime = RuntimeController(
      configProvider: () => _activeSettings?.doc ?? _emptyDoc,
      settingsProvider: () => _activeSettings?.app ?? AppSettings.defaults,
      windowsKernel: WindowsKernel(),
      windowsTunStackProvider: () => _tunStack,
      secret: base64UrlEncode(List.generate(24, (_) => random.nextInt(256))),
    );
    _connections = WindowsConnectionMonitor(
      _runtime,
      () => {..._activeProfile.groupNames, 'GLOBAL'},
    );
    _runtime.addListener(_onRuntimeChanged);
    _lifecycle = AppLifecycleListener(onExitRequested: _onExitRequested);
    _initialize();
  }

  @override
  void dispose() {
    _pageMotion.dispose();
    _lifecycle.dispose();
    _searchFocus.dispose();
    _connectionSearchFocus.dispose();
    _logSearchFocus.dispose();
    _search.dispose();
    _connections.dispose();
    _runtime.removeListener(_onRuntimeChanged);
    _runtime.dispose();
    _activeSettings?.dispose();
    super.dispose();
  }

  void _onRuntimeChanged() {
    final changing =
        _runtime.isBusy || _runtime.restarting || _runtime.isTemporaryConfig;
    if (mounted && (_phase != _runtime.phase || _coreChanging != changing)) {
      setState(() {
        _phase = _runtime.phase;
        _coreChanging = changing;
      });
    }
  }

  Future<AppExitResponse> _onExitRequested() async {
    if (_speedTesting) {
      _notify('结束测速后即可关闭窗口');
      return AppExitResponse.cancel;
    }
    if (_busy || !await _canLeave()) return AppExitResponse.cancel;
    try {
      await _runtime.shutdownWindows();
    } catch (_) {
      // 窗口退出时由原生 Job 关闭本应用的内核。
    }
    return AppExitResponse.exit;
  }

  Future<bool> _canLeave() async =>
      await _editor.currentState?.confirmLeave() ?? true;

  Future<void> _initialize() async {
    _prefs = await AppPrefs.load(directory: widget.store.dir.parent);
    await _load();
    try {
      final elevated = await WindowsKernel.isElevated();
      if (mounted) setState(() => _admin = elevated);
    } on MissingPluginException {
      // Widget tests have no native window.
    }
    try {
      final version = (await PackageInfo.fromPlatform()).version;
      if (mounted) setState(() => _appVersion = version);
    } catch (_) {
      // 版本信息与配置编辑独立。
    }
  }

  Future<void> _load({String? select, String? active}) async {
    try {
      final items = await widget.store.list();
      final name = active ?? _activeSettings?.fileName ?? _prefs?.activeProfile;
      final activeFile = items.any((item) => item.fileName == name)
          ? name
          : items.firstOrNull?.fileName;
      final settings = activeFile == null
          ? null
          : await SettingsState.load(widget.store, activeFile);
      final oldSettings = _activeSettings;
      if (!mounted) {
        settings?.dispose();
        return;
      }
      final wanted = select ?? _current;
      final next = items.any((item) => item.fileName == wanted)
          ? wanted
          : items.firstOrNull?.fileName;
      setState(() {
        _profiles = items;
        _activeSettings = settings;
        _activeProfile = Profile.from(settings?.doc ?? _emptyDoc);
        _loading = false;
        _error = null;
        if (next != _current) _selectFile(next);
        if (select != null) _showPage(_DesktopPage.edit);
      });
      oldSettings?.dispose();
      await _loadProfileInfo(items);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '无法读取配置库：$error';
      });
    }
  }

  Future<void> _loadProfileInfo(List<StoredProfile> profiles) async {
    final info = <String, DesktopProfileInfo>{};
    for (final profile in profiles) {
      if (!mounted || !identical(_profiles, profiles)) return;
      final file = profile.fileName;
      try {
        final meta = await widget.store.readMeta(file);
        final text = await widget.store.read(file);
        info[file] = (
          origin: ProfileOrigin.fromMeta(meta),
          summary: ConfigSummary.fromText(text),
        );
      } on FileSystemException {
        // 单份配置可能已被移走。
      }
    }
    if (!mounted || !identical(_profiles, profiles)) return;
    setState(() => _profileInfo = info);
  }

  void _selectFile(String? fileName) {
    _current = fileName;
    _editor = GlobalKey<EditorPageState>();
  }

  Future<void> _withProfileAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } on ConfigEditException catch (error) {
      _notify(error.message);
    } catch (error) {
      _notify('配置操作失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(StoredProfile profile) => _withProfileAction(() async {
    if ((_page == _DesktopPage.edit && _current == profile.fileName) ||
        !await _canLeave() ||
        !mounted) {
      return;
    }
    if (_speedTesting && profile.fileName == _activeSettings?.fileName) {
      _notify('请在测速结束后编辑运行配置');
      return;
    }
    setState(() {
      _selectFile(profile.fileName);
      _showPage(_DesktopPage.edit);
    });
  });

  Future<void> _navigate(_DesktopPage page) => _withProfileAction(() async {
    if (_page == page || !await _canLeave() || !mounted) return;
    setState(() => _showPage(page));
  });

  void _showPage(_DesktopPage page) {
    if (_page == page) return;
    _page = page;
    if (page != _DesktopPage.connections) _inspectProcess = null;
    final motion = Motion.of(context);
    if (motion.reduceMotion) {
      _pageMotion.value = 1;
    } else {
      _pageMotion
        ..duration = motion.expand
        ..forward(from: 0);
    }
  }

  Future<void> _inspect(String process) => _withProfileAction(() async {
    if (!await _canLeave() || !mounted) return;
    setState(() {
      _inspectProcess = process;
      _showPage(_DesktopPage.connections);
    });
  });

  Future<void> _focusSearch() async {
    if (_page == _DesktopPage.connections) {
      _connectionSearchFocus.requestFocus();
      return;
    }
    if (_page == _DesktopPage.tools) {
      _logSearchFocus.requestFocus();
      return;
    }
    if (_page == _DesktopPage.edit) {
      _editor.currentState?.focusDesktopSearch();
      return;
    }
    if (_page == _DesktopPage.profiles) {
      _searchFocus.requestFocus();
      return;
    }
    await _navigate(_DesktopPage.profiles);
    if (!mounted || _page != _DesktopPage.profiles) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _page == _DesktopPage.profiles) {
        _searchFocus.requestFocus();
      }
    });
  }

  Future<void> _setTunStack(String? stack) => _withProfileAction(() async {
    if (_runtime.phase == RuntimePhase.running || _runtimeLocked) return;
    await _prefs?.setWindowsTunStack(stack);
  });

  Future<void> _requestElevation() async {
    if (_busy || _runtimeLocked || _runtime.phase == RuntimePhase.running) {
      return;
    }
    if (await WindowsKernel.relaunchElevated()) await closeDesktopWindow();
  }

  Future<void> _startKernel() async {
    if (_activeSettings == null || _busy || _runtimeLocked) {
      return;
    }
    if (_tunStack != null && !_admin) {
      await _requestElevation();
      return;
    }
    if (await _runtime.start() || !mounted) return;
    final report = _runtime.startupReport;
    if (report != null && await showStartupIssuesDialog(context, report)) {
      if (mounted) await _runtime.start(force: true);
    }
  }

  Future<void> _showCommands() async {
    if (_commandsOpen || _busy || _loading) return;
    final running = _runtime.phase == RuntimePhase.running;
    final active = _profiles
        .where((profile) => profile.fileName == _activeSettings?.fileName)
        .firstOrNull;
    final canChangeRuntime = !_runtimeLocked;
    _commandsOpen = true;
    DesktopCommand? chosen;
    try {
      chosen = await showDesktopCommands(context, [
        DesktopCommand(
          icon: Icons.space_dashboard_outlined,
          label: '前往概览',
          hint: 'Alt+1',
          keywords: '主页 流量',
          run: () => _navigate(_DesktopPage.overview),
        ),
        DesktopCommand(
          icon: Icons.folder_outlined,
          label: '打开配置库',
          hint: 'Alt+2',
          run: () => _navigate(_DesktopPage.profiles),
        ),
        DesktopCommand(
          icon: Icons.swap_vert_circle_outlined,
          label: '查看连接',
          hint: 'Alt+3',
          keywords: '流量 进程 规则',
          run: () => _navigate(_DesktopPage.connections),
        ),
        if (active != null && canChangeRuntime)
          DesktopCommand(
            icon: running
                ? Icons.stop_circle_outlined
                : Icons.play_circle_outline,
            label: running
                ? '停止内核'
                : _tunStack != null && !_admin
                ? '授权 TUN'
                : '启动内核',
            run: running ? _runtime.stop : _startKernel,
          ),
        DesktopCommand(
          icon: Icons.terminal_outlined,
          label: '诊断与测速',
          hint: 'Alt+4',
          keywords: '查看 日志 内核',
          run: () => _navigate(_DesktopPage.tools),
        ),
        if (active != null)
          DesktopCommand(
            icon: Icons.tune,
            label: '编辑已选配置',
            hint: active.name,
            run: () => _open(active),
          ),
        DesktopCommand(
          icon: Icons.add,
          label: '新建配置',
          hint: 'Ctrl+N',
          run: _create,
        ),
        DesktopCommand(
          icon: Icons.file_download_outlined,
          label: '导入配置',
          hint: 'Ctrl+O',
          run: _import,
        ),
        if (canChangeRuntime)
          for (final profile in _profiles)
            if (profile.fileName != _activeSettings?.fileName)
              DesktopCommand(
                icon: Icons.description_outlined,
                label: '选用 ${profile.name}',
                hint: running ? '切换时会重启内核' : profile.fileName,
                keywords: '切换 配置 ${profile.fileName}',
                run: () async {
                  await _navigate(_DesktopPage.profiles);
                  if (mounted && _page == _DesktopPage.profiles) {
                    await _selectRuntimeProfile(profile.fileName);
                  }
                },
              ),
      ]);
    } finally {
      _commandsOpen = false;
    }
    if (mounted) chosen?.run();
  }

  Future<void> _selectRuntimeProfile(String fileName) =>
      _withProfileAction(() async {
        if (fileName == _activeSettings?.fileName || _runtimeLocked) return;
        final settings = await SettingsState.load(widget.store, fileName);
        if (!mounted) {
          settings.dispose();
          return;
        }
        setState(() => _switchingFile = fileName);
        try {
          if (!settings.valid) {
            _notify('这份配置的 YAML 无法解析，请先编辑修复。');
            return;
          }
          final restart = _runtime.phase == RuntimePhase.running;
          if (restart) {
            await _runtime.stop();
            if (_runtime.phase != RuntimePhase.idle) return;
          }
          if (!mounted) return;
          final previous = _activeSettings;
          setState(() {
            _activeSettings = settings;
            _activeProfile = Profile.from(settings.doc);
          });
          previous?.dispose();
          await _prefs?.setActiveProfile(fileName);
          if (mounted && restart) await _runtime.start();
        } finally {
          if (!identical(settings, _activeSettings)) settings.dispose();
          if (mounted) setState(() => _switchingFile = null);
        }
      });

  Future<void> _create() => _withProfileAction(() async {
    final name = await _askName('我的配置');
    if (name == null || !mounted || !await _canLeave() || !mounted) return;
    final created = await widget.store.create(
      name,
      ProfileStore.starterConfig(name: name),
    );
    await _load(select: created.fileName);
  });

  Future<void> _import() => _withProfileAction(() async {
    final input = await showProfileImportDialog(context);
    if (input == null || !mounted || input.text.trim().isEmpty) return;
    final text = input.text.trim();
    var name = input.name.isEmpty ? '导入的配置' : input.name;
    final isSubscription = looksLikeSubscriptionUrl(text);
    final String yaml;
    if (isSubscription) {
      _notify('正在拉取订阅…');
      final result = await fetchSubscription(text);
      final title = result.title?.trim();
      if (title != null && title.isNotEmpty) name = title;
      yaml = profileYamlFromSubscription(result, name);
    } else {
      yaml = buildConfigFromText(text, name: name);
    }
    if (!mounted || !await _canLeave() || !mounted) return;
    final created = await widget.store.create(
      name,
      yaml,
      imported: true,
      subscriptionUrl: isSubscription ? text : null,
    );
    await _load(select: created.fileName);
    _notify('已导入「${created.name}」');
  });

  Future<void> _rename(StoredProfile profile) => _withProfileAction(() async {
    final name = await _askName(profile.name);
    if (name == null || name == profile.name || !mounted) return;
    final currentProfile = profile.fileName == _current;
    final runningProfile = profile.fileName == _activeSettings?.fileName;
    final renamed = await widget.store.rename(profile.fileName, name);
    await _load(
      select: currentProfile ? renamed : null,
      active: runningProfile ? renamed : null,
    );
    if (runningProfile) await _prefs?.setActiveProfile(renamed);
  });

  Future<void> _delete(StoredProfile profile) => _withProfileAction(() async {
    final approved = await confirmDelete(
      context,
      title: '删除「${profile.name}」？',
      message: '配置文件、订阅设置和未保存的改动都会移除。',
    );
    if (!approved || !mounted) return;
    if (profile.fileName == _current && _editor.currentState?.saving == true) {
      _notify('正在保存，请稍后再删除。');
      return;
    }
    final runningProfile = profile.fileName == _activeSettings?.fileName;
    if (runningProfile) {
      if (_runtimeLocked) return;
      await _runtime.stop();
      if (_runtime.pid != null) return;
    }
    await widget.store.delete(profile.fileName);
    await _load();
    if (runningProfile) {
      await _prefs?.setActiveProfile(_activeSettings?.fileName);
    }
  });

  Future<String?> _askName(String initial) async {
    final input = await showTextInputDialog(
      context,
      title: '配置名称',
      initial: initial,
      label: '名称',
      confirmLabel: '确定',
    );
    final name = input?.trim();
    return name == null || name.isEmpty ? null : name;
  }

  void _notify(String message) {
    if (mounted) showToast(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final selected = _profiles
        .where((item) => item.fileName == _current)
        .firstOrNull;
    final active = _profiles
        .where((item) => item.fileName == _activeSettings?.fileName)
        .firstOrNull;
    final prefs = _prefs;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): _create,
        const SingleActivator(LogicalKeyboardKey.keyO, control: true): _import,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _focusSearch,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true):
            _showCommands,
        for (final page in _DesktopPage.values)
          if (page.key case final key?)
            SingleActivator(key, alt: true): () => _navigate(page),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: Column(
            children: [
              const Hairline(),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, bounds) => Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _sidebar(compact: bounds.maxWidth < 920, active: active),
                      VerticalDivider(width: 1, color: colors.outlineVariant),
                      Expanded(
                        child: _loading
                            ? const Center(child: CircularProgressIndicator())
                            : _error != null
                            ? EmptyHint(
                                icon: Icons.error_outline,
                                title: '打开配置库失败',
                                message: _error,
                                action: TextButton(
                                  onPressed: _load,
                                  child: const Text('重试'),
                                ),
                              )
                            : FadeTransition(
                                opacity: _pageFade,
                                child: SlideTransition(
                                  position: _pageSlide,
                                  child: IndexedStack(
                                    index: _page.index,
                                    sizing: StackFit.expand,
                                    children: [
                                      _pageContent(
                                        _DesktopPage.overview,
                                        DesktopOverview(
                                          runtime: _runtime,
                                          active: active,
                                          busy: _busy || _coreChanging,
                                          testing: _speedTesting,
                                          visible:
                                              _page == _DesktopPage.overview,
                                          connections: _connections,
                                          tunStack: _tunStack,
                                          admin: _admin,
                                          onTunStack: _setTunStack,
                                          onStart: _startKernel,
                                          onOpenTools: () =>
                                              _navigate(_DesktopPage.tools),
                                          onOpenConnections: () => _navigate(
                                            _DesktopPage.connections,
                                          ),
                                          onInspectProcess: _inspect,
                                          onOpenProfiles: () =>
                                              _navigate(_DesktopPage.profiles),
                                        ),
                                      ),
                                      _pageContent(
                                        _DesktopPage.profiles,
                                        DesktopProfiles(
                                          profiles: _profiles,
                                          info: _profileInfo,
                                          activeFile: active?.fileName,
                                          activeStatus: _activeStatus,
                                          switchingFile: _switchingFile,
                                          search: _search,
                                          searchFocus: _searchFocus,
                                          onActivate: _busy || _runtimeLocked
                                              ? null
                                              : _selectRuntimeProfile,
                                          onEdit: _busy ? null : _open,
                                          onRename: _busy ? null : _rename,
                                          onDelete: _busy || _speedTesting
                                              ? null
                                              : _delete,
                                          onCreate: _busy ? null : _create,
                                          onImport: _busy ? null : _import,
                                        ),
                                      ),
                                      _pageContent(
                                        _DesktopPage.connections,
                                        DesktopConnections(
                                          monitor: _connections,
                                          visible:
                                              _page == _DesktopPage.connections,
                                          searchFocus: _connectionSearchFocus,
                                          inspectProcess: _inspectProcess,
                                          onOpenOverview: () =>
                                              _navigate(_DesktopPage.overview),
                                        ),
                                      ),
                                      _pageContent(
                                        _DesktopPage.tools,
                                        prefs == null
                                            ? const SizedBox.shrink()
                                            : DesktopTools(
                                                runtime: _runtime,
                                                prefs: prefs,
                                                visible:
                                                    _page == _DesktopPage.tools,
                                                profileName: active?.name,
                                                nodes: [
                                                  for (final node
                                                      in _activeProfile.proxies)
                                                    node.name,
                                                ],
                                                appVersion: _appVersion,
                                                searchFocus: _logSearchFocus,
                                                canTest:
                                                    !_busy && !_runtimeLocked,
                                                onTesting: (testing) =>
                                                    setState(
                                                      () => _speedTesting =
                                                          testing,
                                                    ),
                                              ),
                                      ),
                                      if (_page == _DesktopPage.edit &&
                                          selected != null)
                                        EditorPage(
                                          key: _editor,
                                          store: widget.store,
                                          fileName: selected.fileName,
                                          displayName: selected.name,
                                          embedded: true,
                                          autoSave: false,
                                          runtime: _runtime,
                                          isActiveProfile:
                                              selected.fileName ==
                                              active?.fileName,
                                          cachedDelays:
                                              _prefs?.latenciesOf(
                                                selected.fileName,
                                              ) ??
                                              const {},
                                          onSaved: _load,
                                          onDesktopBack: () =>
                                              _navigate(_DesktopPage.profiles),
                                        )
                                      else
                                        const SizedBox.shrink(),
                                    ],
                                  ),
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
              _statusBar(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pageContent(_DesktopPage page, Widget child) => TickerMode(
    enabled: _page == page,
    child: ExcludeFocus(
      excluding: _page != page,
      child: FocusTraversalGroup(child: child),
    ),
  );

  Widget _sidebar({required bool compact, required StoredProfile? active}) {
    final colors = Theme.of(context).colorScheme;
    final selected = _page == _DesktopPage.edit ? _DesktopPage.profiles : _page;
    final command = _busy || _loading ? null : _showCommands;
    return SizedBox(
      width: compact ? 58 : 195,
      child: Material(
        color: colors.surfaceContainerLow,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 7 : 12,
            17,
            compact ? 7 : 12,
            12,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DesktopCommandLauncher(compact: compact, onTap: command),
              const SizedBox(height: 18),
              Expanded(
                child: ListView(
                  primary: false,
                  padding: EdgeInsets.zero,
                  children: [
                    for (final page in _DesktopPage.values)
                      if (page.key != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: _navigationItem(
                            page,
                            selected == page,
                            compact,
                          ),
                        ),
                  ],
                ),
              ),
              if (!compact && active != null)
                Tooltip(
                  message: active.fileName,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer,
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.description_outlined,
                          size: 17,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 4,
                            children: [
                              Text('当前配置', style: hintStyle(context)),
                              Text(
                                active.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colors.onSurface,
                                ),
                              ),
                            ],
                          ),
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

  Widget _navigationItem(_DesktopPage page, bool selected, bool compact) {
    final colors = Theme.of(context).colorScheme;
    final shortcut = 'Alt+${page.index + 1}';
    final radius = BorderRadius.circular(8);
    return Tooltip(
      message: compact ? '${page.label}  $shortcut' : shortcut,
      child: Semantics(
        label: compact ? page.label : null,
        selected: selected,
        button: true,
        child: Material(
          color: selected ? colors.primaryContainer : Colors.transparent,
          borderRadius: radius,
          child: AppInkWell(
            key: ValueKey('desktop-nav-${page.name}'),
            borderRadius: radius,
            pressScale: false,
            onTap: _busy ? null : () => _navigate(page),
            hoverColor: colors.primary.withValues(alpha: 0.08),
            focusColor: colors.primary.withValues(alpha: 0.13),
            child: SizedBox(
              height: 41,
              child: Row(
                mainAxisAlignment: compact
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  if (!compact) const SizedBox(width: 11),
                  Icon(
                    page.icon,
                    size: 19,
                    color: selected ? colors.primary : colors.onSurfaceVariant,
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        page.label,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: selected
                              ? colors.onPrimaryContainer
                              : colors.onSurface,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _statusBar() {
    final colors = Theme.of(context).colorScheme;
    final color = _speedTesting
        ? context.semantic.warn
        : runtimeStatusColor(context, _phase);
    final mode = switch (_tunStack) {
      'gvisor' => 'TUN · gVisor',
      'system' => 'TUN · System',
      'mixed' => 'TUN · Mixed',
      _ => '本地代理端口',
    };
    return Material(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          const Hairline(),
          SizedBox(
            height: 28,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13),
              child: Row(
                children: [
                  StatusDot(color: color, size: 6),
                  const SizedBox(width: 7),
                  Text(
                    _kernelStatus,
                    style: TextStyle(fontSize: 11, color: color),
                  ),
                  const SizedBox(width: 12),
                  Text(mode, style: hintStyle(context)),
                  const Spacer(),
                  if (_appVersion.isNotEmpty)
                    Text(
                      'v$_appVersion',
                      style: mono(10, color: colors.onSurfaceVariant),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
