part of 'sidebar.dart';

// Switching the list between this computer, the SSH hosts and the computers
// linked to, and the starred ones kept at hand. Nothing of the linked
// computers' shows while none is linked.

extension _HostShortcuts on _SidebarState {
  bool get _hasDevices => widget.linkedDesktop?.hosts.isNotEmpty ?? false;

  /// Whether the list has everything: this computer's, the SSH hosts' and the
  /// linked computers'.
  bool get _allHosts =>
      _workspace.sidebarAllHosts ||
      (_hasDevices && _workspace.sidebarAllSelected);

  /// Whether a starred SSH host or computer is there to show (see
  /// [_favoriteTargets]).
  bool get _hasShortcuts {
    final keys = _workspace.favoriteHosts;
    if (keys.isEmpty) return false;
    return _workspace.sshHosts.any((host) => keys.contains('ssh:$host')) ||
        (widget.linkedDesktop?.hosts.any(
              (host) => keys.contains('desktop:${host.id}'),
            ) ??
            false);
  }

  void _selectAllHosts() {
    _workspace.sidebarAllHosts = true;
    widget.linkedDesktop?.showAllHosts();
  }

  void _selectSidebarHost(String? host) {
    _workspace.sidebarHost = host;
    widget.leaveLinkedDesktop?.call();
  }

  void _selectDesktop(String id) {
    widget.onOpened?.call();
    widget.linkedDesktop!.selectHost(id);
  }

  Widget Function(bool, Color) _favoriteAction(String id) {
    final starred = _workspace.favoriteHosts.contains(id);
    final l10n = context.l10n;
    return (hovered, color) => IdeHover(
      message: starred ? l10n.sidebarUnfavoriteHost : l10n.sidebarFavoriteHost,
      child: Semantics(
        button: true,
        toggled: starred,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _workspace.setFavoriteHost(id, !starred),
          child: SizedBox.square(
            dimension: 26,
            child:
                starred ||
                    hovered ||
                    !RendererBinding.instance.mouseTracker.mouseIsConnected
                ? Icon(
                    starred ? Codicons.starFull : Codicons.starEmpty,
                    size: 14,
                    color: color,
                  )
                : null,
          ),
        ),
      ),
    );
  }

  /// The starred ones there are, in the order starred: a computer may not be
  /// restored yet, or a window may have none.
  List<_HostButton> _favoriteTargets(SidebarMenuState menu) {
    if (!_hasShortcuts) return const [];
    final keys = _workspace.favoriteHosts;
    final link = widget.linkedDesktop;
    final filtered = link?.filteredHost;
    final choices = <String, _HostButton>{};
    for (final host in _workspace.sshHosts) {
      final key = 'ssh:$host';
      if (!keys.contains(key)) continue;
      final ssh = SshHosts.instance[host];
      choices[key] = _HostButton(
        label: _workspace.hostLabel(host),
        hint: '$host · ${_hostStateLabel(context.l10n, ssh)}',
        leading: _HostDot(ssh),
        selected: filtered == null && _workspace.sidebarHost == host,
        onTap: () {
          menu.close();
          _selectSidebarHost(host);
        },
      );
    }
    for (final host in link?.hosts ?? const <LinkedDesktop>[]) {
      final key = 'desktop:${host.id}';
      if (!keys.contains(key)) continue;
      final connected = link!.isConnected(host.id);
      final status = connected
          ? context.l10n.sidebarHostConnected
          : context.l10n.sidebarHostIdle;
      choices[key] = _HostButton(
        label: host.name,
        hint: '${host.name} · $status',
        leading: _LinkedDot(connected),
        selected: filtered?.id == host.id,
        onTap: () {
          menu.close();
          _selectDesktop(host.id);
        },
      );
    }
    return [for (final key in keys) ?choices[key]];
  }

  Widget _hostShortcuts(
    SidebarMenuState menu,
    List<_HostButton> favorites,
    String current,
    ThreadStatus? attention,
  ) {
    final l10n = context.l10n;
    final local = _filteredDesktop == null;
    final all = local && _allHosts;
    final here = local && !all && _workspace.sidebarHost == null;
    final selected = favorites.where((button) => button.selected).firstOrNull;
    final other = !all && !here && selected == null;
    // With too little room All and this computer are icons first, then the
    // starred ones their initials, right to left, and gone last: each was
    // starred to be here. The active one (otherwise the first) keeps its name.
    GiveWay base(
      String label,
      bool active,
      VoidCallback onTap, {
      bool layers = false,
    }) {
      void select() {
        menu.close();
        onTap();
      }

      return GiveWay(
        _HostButton(label: label, selected: active, onTap: select),
        priority: layers ? 0 : 1,
        compact: _HostButton(
          label: label,
          selected: active,
          onTap: select,
          icon: layers ? Codicons.layers : Codicons.deviceDesktop,
        ),
      );
    }

    return IntrinsicWidth(
      child: OpticalControlSurface.segmentedTrack(
        borderRadius: BorderRadius.circular(7),
        padding: const EdgeInsets.all(2),
        fallbackDecoration: BoxDecoration(
          color: AppColors.text.withValues(alpha: 0.055),
          borderRadius: BorderRadius.circular(7),
        ),
        child: GiveWayRow(
          children: [
            base(l10n.sidebarAllHosts, all, _selectAllHosts, layers: true),
            base(l10n.sidebarThisMachine, here, () => _selectSidebarHost(null)),
            for (final button in favorites)
              if (button == (selected ?? favorites.first))
                GiveWay.fill(
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 58),
                    child: button,
                  ),
                  minWidth: 58,
                )
              else
                GiveWay(button, priority: 2, compact: button.brief, goes: true),
            GiveWay(
              _HostButton(
                key: _hostIconKey,
                label: l10n.sidebarSwitchHost,
                hint: [if (other) current, l10n.sidebarSwitchHost].join('\n'),
                selected: other || menu.isOpen,
                icon: Icons.keyboard_arrow_down_rounded,
                attention: attention,
                onTap: menu.open,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HostButton extends StatelessWidget {
  const _HostButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.hint,
    this.leading,
    this.icon,
    this.attention,
    this.initial = false,
  });

  /// It by its initial alone.
  _HostButton get brief => _HostButton(
    label: label,
    hint: hint,
    leading: leading,
    selected: selected,
    onTap: onTap,
    initial: true,
  );

  final String label;
  final String? hint;
  final bool selected;
  final VoidCallback onTap;
  final Widget? leading;
  final IconData? icon;
  final ThreadStatus? attention;
  final bool initial;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppColors.text : AppColors.textMuted;
    final radius = BorderRadius.circular(5);
    return IdeHover(
      message: hint ?? label,
      excludeFromSemantics: true,
      child: Semantics(
        label: label,
        button: true,
        selected: selected,
        excludeSemantics: true,
        onTap: onTap,
        child: HoverBuilder(
          cursor: SystemMouseCursors.click,
          builder: (context, hovered) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints.tightFor(height: 20)
                  .copyWith(maxWidth: 100),
              child: OpticalControlSurface.segmentedItem(
                selected: selected,
                hovered: hovered,
                borderRadius: radius,
                padding: EdgeInsets.symmetric(
                  horizontal: icon != null
                      ? 3
                      : leading == null
                      ? 6
                      : 5,
                ),
                fallbackDecoration: BoxDecoration(
                  color: selected
                      ? AppColors.code
                      : hovered
                      ? AppColors.hover
                      : null,
                  borderRadius: radius,
                  boxShadow: selected
                      ? const [
                          BoxShadow(
                            color: Color(0x18000000),
                            blurRadius: 2,
                            offset: Offset(0, 1),
                          ),
                        ]
                      : null,
                ),
                child: _buildContent(color),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(Color color) => Row(
    mainAxisSize: MainAxisSize.min,
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      if (leading case final dot?) ...[dot, const SizedBox(width: 4)],
      if (icon case final glyph?)
        Stack(
          clipBehavior: Clip.none,
          children: [
            Icon(glyph, size: 14, color: color),
            if (attention != null)
              Positioned(
                top: -1,
                right: -1,
                child: Icon(
                  Codicons.circleFilled,
                  size: 6,
                  color: attention == ThreadStatus.needsInput
                      ? StatusIndicator.needsInputColor
                      : AppColors.accent,
                ),
              ),
          ],
        )
      else
        Flexible(
          child: Text(
            initial ? label.characters.first : label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: 11.5,
              height: 1.15,
              leadingDistribution: TextLeadingDistribution.even,
              // A weight change also changes the width of the tab.
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
    ],
  );
}

/// Whether a linked computer is connected to, beside its name.
class _LinkedDot extends StatelessWidget {
  const _LinkedDot(this.connected);

  final bool connected;

  @override
  Widget build(BuildContext context) => Container(
    width: 6,
    height: 6,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      color: connected ? themeColors['charts.green'] : AppColors.textFaint,
    ),
  );
}
