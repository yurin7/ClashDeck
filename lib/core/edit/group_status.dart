import '../model/profile.dart';

/// 组卡头上「当前出口」这一行要显示什么。
///
/// - `load-balance`：内核按连接自动分摊，没有单一出口 → 显示节点数；
/// - `url-test`：取已测延迟里最低的那个，附「最低延迟」；
/// - `fallback`：优先按成员顺序取首个延迟可用的节点，没数据就退回运行时选中的成员；
/// - 其它（select/DEFAULT/relay）：直接用运行时选中的成员。
///
/// 返回 null 表示这一行不显示。
String? groupCurrentLabel({
  required GroupEntry group,
  required Map<String, int?> delays,
  String? selectedName,
}) {
  if (group.type == 'load-balance') {
    return group.members.isEmpty ? null : '自动均衡 · ${group.members.length} 节点';
  }
  if (group.type == 'fallback') {
    String? active;
    for (final name in group.members) {
      if (delays[name] != null) {
        active = name;
        break;
      }
    }
    active ??= selectedName != null && group.members.contains(selectedName)
        ? selectedName
        : null;
    return active == null ? null : '当前 $active';
  }
  if (group.type != 'url-test') {
    return selectedName != null && group.members.contains(selectedName)
        ? '当前 $selectedName'
        : null;
  }
  String? best;
  int? bestDelay;
  for (final name in group.members) {
    final delay = delays[name];
    if (delay == null) continue;
    if (bestDelay == null || delay < bestDelay) {
      best = name;
      bestDelay = delay;
    }
  }
  best ??= selectedName != null && group.members.contains(selectedName)
      ? selectedName
      : null;
  if (best == null) return null;
  return '当前 $best · 最低延迟';
}

/// 组卡外框的严重程度：红=跑不起来，黄=能跑但可疑。
enum GroupCardIssue { none, warning, error }

/// 判定一个组卡该不该报警。
///
/// 红：空组（且非运行时计算 / 订阅组）、relay 少于 2 个成员、成员既不是节点也不是已知组、组名重复。
/// 黄：组能跑，但成员全是 DIRECT/REJECT（这类组不会真的走代理）。
GroupCardIssue groupCardIssue({
  required GroupEntry group,
  required Profile profile,
}) {
  if (group.members.isEmpty &&
      !group.computedMembers &&
      group.useProviders.isEmpty) {
    return GroupCardIssue.error;
  }
  if (group.type == 'relay' &&
      group.members.length < 2 &&
      !group.computedMembers &&
      group.useProviders.isEmpty) {
    return GroupCardIssue.error;
  }
  final proxyNames = profile.proxyNames;
  final groupNames = profile.groupNames;
  for (final member in group.members) {
    final builtin = Profile.builtinTargets.contains(member);
    if (!builtin &&
        !proxyNames.contains(member) &&
        !groupNames.contains(member)) {
      return GroupCardIssue.error;
    }
  }
  if (profile.groups.where((g) => g.name == group.name).length > 1) {
    return GroupCardIssue.error;
  }
  if (group.members.isNotEmpty &&
      group.members.every((m) => m == 'DIRECT' || m == 'REJECT')) {
    return GroupCardIssue.warning;
  }
  return GroupCardIssue.none;
}
