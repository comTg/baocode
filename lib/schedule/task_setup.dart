import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../chat/chat_session.dart';
import '../kernel/agent_kernel.dart';
import '../kernel/kernel_types.dart';
import '../models/model_provider.dart' show parseModelRef;
import '../workspace/workspace.dart';

/// How the model a task was set to stands in a conversation of its agent.
enum TaskModel {
  /// It is on it.
  on,

  /// It can be: its agent takes none to start on (native Codex).
  offered,

  /// Its agent has not listed its models: it is to say.
  unknown,
  gone,
}

/// What a task's conversations start on (its model, its approvals…), as
/// picked in a [ChatSession] and as put to one.
abstract final class TaskSetup {
  /// The approvals that leave no one to be asked, those that let most be
  /// done first: a task runs with no one at the computer. Not full access,
  /// which is for the user to pick.
  static const unattended = ['auto', 'auto-review', 'dontAsk', 'sandbox-only'];

  /// How far approvals let an agent go unasked, from what is only
  /// pre-approved to everything.
  static const _reach = {
    'dontAsk': 0,
    'default': 0,
    'acceptEdits': 1,
    'untrusted': 1,
    'on-request': 1,
    'sandbox-only': 1,
    'auto': 2,
    'auto-review': 2,
    'bypassPermissions': 3,
    'full-access': 3,
  };

  /// How far [settings]' approvals go (those of any upstream there); ones
  /// not known, as far as may be.
  static int reachOf(Map<String, String> settings) {
    final permission = KernelChoiceKind.permission.name;
    var most = 0;
    for (final MapEntry(:key, :value) in settings.entries) {
      if (key != permission && !key.endsWith('.$permission')) continue;
      most = math.max(most, _reach[value] ?? 3);
    }
    return most;
  }

  /// What a task an agent makes in [session] starts on: the model that is
  /// on, and approvals that go no further than its own. Not full access
  /// either, which is the user's to give, on the task's page; nor those
  /// that ask before everything, with no one there to.
  static Map<String, String> from(ChatSession session) {
    final permission = KernelChoiceKind.permission.name;
    final offered = [...?session.permissions?.options.map((o) => o.id)];
    return {
      for (final MapEntry(:key, :value) in of(session, const {}).entries)
        if (!key.endsWith(permission)) key: value,
      permission: switch (session.selected(KernelChoiceKind.permission)) {
        'bypassPermissions' || 'auto' when offered.contains('auto') => 'auto',
        'acceptEdits' => 'acceptEdits',
        _ => 'dontAsk',
      },
    };
  }

  /// A conversation of [project]'s never sent anything, for a task's model
  /// and approvals to be picked in: on [kernel] and [settings] (what is
  /// picked of an upstream's own approvals is put in these).
  static ChatSession conversation(
    Workspace workspace,
    Project project, {
    required KernelDescriptor kernel,
    required Map<String, String> settings,
    required ValueListenable<bool> codexAgentEnabled,
  }) => ChatSession(
    kernel: kernel,
    kernels: workspace.kernels,
    codexAgentEnabled: codexAgentEnabled,
    kernelContext: workspace.contextOn(
      project,
      settings,
      picked: (key, value) => settings[key] = value,
    ),
    historyCount: 0,
    allowHandoff: false,
  );

  /// Puts [session] on the approvals [wanted], or, where it has none such,
  /// on those that leave no one to be asked.
  static void settleApprovals(ChatSession session, {String? wanted}) {
    final approvals = session.permissions;
    if (approvals == null || session.permissionScope != null) return;
    for (final id in [?wanted, ...unattended]) {
      final option = approvals.options.where((o) => o.id == id).firstOrNull;
      if (option == null) continue;
      if (option.id != approvals.selected.id) approvals.onSelected(option);
      return;
    }
  }

  /// What [session] is on, by [KernelChoiceKind]'s name, as a new one
  /// takes it; an upstream's approvals of its own from [picked], where they
  /// are kept (see [Workspace.contextOn]).
  static Map<String, String> of(
    ChatSession session,
    Map<String, String> picked,
  ) {
    final settings = <String, String>{};
    final model = session.selected(KernelChoiceKind.model);
    if (model != null) settings[KernelChoiceKind.model.name] = model;
    if (session.permissionScope case final scope?) {
      final key = kernelSettingKey(KernelChoiceKind.permission, scope.id);
      if (picked[key] case final permission?) settings[key] = permission;
    } else if (session.selected(KernelChoiceKind.permission)
        case final permission?) {
      settings[KernelChoiceKind.permission.name] = permission;
    }
    for (final kind in const [
      KernelChoiceKind.effort,
      KernelChoiceKind.context,
      KernelChoiceKind.fast,
    ]) {
      final value = session.selected(kind);
      if (value == null) continue;
      settings[kind.name] = value;
      if (model != null) settings[modelSettingKey(kind, model)] = value;
    }
    return settings;
  }

  /// How [settings]' model stands in [session], started on them.
  static TaskModel modelOf(ChatSession session, Map<String, String> settings) {
    final model = settings[KernelChoiceKind.model.name];
    if (model == null) return TaskModel.on;
    final models = session.models;
    if (models == null) {
      return session.health.noModel ? TaskModel.gone : TaskModel.unknown;
    }
    if (models.selected.id == model) return TaskModel.on;
    if (models.options.any((option) => option.id == model)) {
      return TaskModel.offered;
    }
    // Claude Code's own not listed yet: the one that stands for them.
    final own = models.options.where((o) => parseModelRef(o.id) == null);
    return parseModelRef(model) == null &&
            own.length == 1 &&
            own.single.id == 'default'
        ? TaskModel.unknown
        : TaskModel.gone;
  }

  /// Puts [session] on [settings]' model and its effort, where it is
  /// [TaskModel.offered].
  static void pickModel(ChatSession session, Map<String, String> settings) {
    final model = settings[KernelChoiceKind.model.name];
    final models = session.models;
    final option = models?.options.where((o) => o.id == model).firstOrNull;
    if (model == null || option == null) return;
    if (models!.selected.id != model) models.onSelected(option);
    final effort = settings[KernelChoiceKind.effort.name];
    for (final setting in session.modelSettings(model)) {
      if (setting.kind != KernelChoiceKind.effort) continue;
      final option = setting.options.where((o) => o.id == effort).firstOrNull;
      if (option != null) setting.onSelected(option);
    }
  }

  /// Completes once [session] lists its models, its agent running for it
  /// ([ChatSession.attach]), or cannot; or [within] on.
  static Future<void> listed(
    ChatSession session, {
    Duration within = const Duration(seconds: 30),
  }) {
    final done = Completer<void>();
    void look() {
      if (done.isCompleted) return;
      if (session.models != null ||
          session.health.status == KernelHealthStatus.failed) {
        done.complete();
      }
    }

    session.addListener(look);
    final timeout = Timer(within, () {
      if (!done.isCompleted) done.complete();
    });
    look();
    return done.future.whenComplete(() {
      timeout.cancel();
      session.removeListener(look);
    });
  }
}
