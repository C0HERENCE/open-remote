// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Draft of a layout being edited in place over the remote picture.
class _VKEditor {
  _VKEditor(this.original, {this.isNew = false}) : layout = original;

  /// The layout as it was saved (or the blank new layout).
  final VKLayout original;
  final bool isNew;
  VKLayout layout;
  final _undo = <VKLayout>[];
  final _redo = <VKLayout>[];
  String? selected;
  bool trying = false;

  /// Leaving: the editor animates out, then [onClosed] runs.
  bool closing = false;
  VoidCallback? onClosed;

  /// Where the side panel last showed, so it slides out on the same side.
  bool panelOnLeft = false;

  /// Portrait: the sheet opens at the top while a low control is selected.
  bool panelOnTop = false;

  /// A size slider drag is in progress (one undo step per drag).
  bool sliding = false;

  /// The finger dragging a control or the resize handle, and how far it
  /// has moved; a touch that barely moves is a tap.
  int? dragPointer;
  double dragTravel = 0;

  /// Side panel: null (closed), 'add', or 'inspect'.
  String? panel;

  /// Picker open for: a new control of this type, or (null type) the
  /// selected control.
  ({VKType? adding})? picker;

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  bool get dirty =>
      isNew || jsonEncode(layout.toJson()) != jsonEncode(original.toJson());

  /// The orientation being arranged; set from the screen on every build.
  bool portrait = false;

  /// The draft placed for the current orientation.
  VKLayout get view => layout.resolved(portrait: portrait);

  VKControl? get selection =>
      view.controls.where((c) => c.id == selected).firstOrNull;

  /// Records the current draft so the next change can be undone.
  void checkpoint() {
    _undo.add(layout);
    if (_undo.length > 100) _undo.removeAt(0);
    _redo.clear();
  }

  /// Stores [control], as placed for the current orientation.
  void replace(VKControl control) => layout = layout.copyWith(
    controls: [
      for (final c in layout.controls)
        c.id == control.id ? c.store(control, portrait: portrait) : c,
    ],
  );

  void undo() {
    if (_undo.isEmpty) return;
    _redo.add(layout);
    layout = _undo.removeLast();
    if (selection == null) selected = null;
  }

  void redo() {
    if (_redo.isEmpty) return;
    _undo.add(layout);
    layout = _redo.removeLast();
    if (selection == null) selected = null;
  }
}

extension _VirtualKeysEditor on _PhoneSessionPageState {
  void _vkEdit(VKLayout layout, {bool isNew = false}) {
    _releaseAllInput();
    _vkLatched.clear();
    _keyboardFocus.unfocus();
    _setState(() {
      _vkMenuOpen = false;
      _vkEditor = _VKEditor(layout, isNew: isNew);
    });
  }

  void _vkChange(void Function(_VKEditor editor) change) {
    final editor = _vkEditor;
    if (editor == null) return;
    _setState(() => change(editor));
  }

  void _vkAdd(VKType type, [List<String> inputs = const []]) {
    final editor = _vkEditor!;
    final layout = editor.layout;
    final placed = editor.view;
    if (layout.controls.length > VKLayout.maxControls) {
      _showHint(S.of(context).vkTooMany);
      return;
    }
    // Start near the middle and step aside from controls already there.
    var at = const Offset(.5, .45);
    for (var i = 0; i < 12; i++) {
      final spot = at;
      if (!placed.controls.any(
        (c) => (Offset(c.cx, c.cy) - spot).distance < .06,
      )) {
        break;
      }
      at = Offset(.5 + (i % 4 - 1.5) * .09, .32 + (i ~/ 4) * .16);
    }
    final control = VKControl(
      id: layout.nextControlId(),
      type: type,
      cx: at.dx,
      cy: at.dy,
      inputs: inputs,
      portrait: editor.portrait ? VKPlace(at.dx, at.dy) : null,
    );
    _vkChange((editor) {
      editor.checkpoint();
      editor.layout = layout.copyWith(controls: [...layout.controls, control]);
      editor
        ..selected = control.id
        ..panel = 'inspect'
        ..picker = null;
    });
  }

  void _vkDuplicate(VKControl control) {
    final layout = _vkEditor!.layout;
    if (layout.controls.length > VKLayout.maxControls) return;
    // Copy both orientations' places, stepped aside.
    final source =
        layout.controls.where((c) => c.id == control.id).firstOrNull ?? control;
    double step(double v) => (v + .05).clamp(0.0, 1.0);
    final place = source.portrait;
    final copy = VKControl(
      id: layout.nextControlId(),
      type: source.type,
      cx: step(source.cx),
      cy: step(source.cy),
      scale: source.scale,
      inputs: source.inputs,
      trigger: source.trigger,
      dpad: source.dpad,
      label: source.label,
      portrait: place == null
          ? null
          : VKPlace(step(place.cx), step(place.cy), place.scale),
    );
    _vkChange((editor) {
      editor.checkpoint();
      editor.layout = layout.copyWith(controls: [...layout.controls, copy]);
      editor.selected = copy.id;
    });
  }

  void _vkDelete(VKControl control) {
    if (!control.type.deletable) return;
    _vkChange((editor) {
      editor.checkpoint();
      editor.layout = editor.layout.copyWith(
        controls: [
          for (final c in editor.layout.controls)
            if (c.id != control.id) c,
        ],
      );
      editor
        ..selected = null
        ..panel = null;
    });
  }

  Future<void> _vkRename() async {
    final editor = _vkEditor;
    if (editor == null) return;
    final s = S.of(context);
    final name = await showOUDialog<String>(
      context,
      builder: (context) =>
          _VKNameDialog(title: s.vkLayoutName, initial: editor.layout.name),
    );
    if (name == null || !mounted || _vkEditor != editor) return;
    _vkChange((editor) {
      editor.checkpoint();
      editor.layout = editor.layout.copyWith(name: name);
    });
  }

  void _vkSave() {
    final editor = _vkEditor;
    if (editor == null) return;
    final s = S.of(context);
    var layout = editor.layout.copyWith(
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      builtIn: false,
    );
    // A built-in layout stays as shipped; saving keeps a copy of your own.
    if (editor.original.builtIn) {
      layout = layout.copyWith(
        id: vkNewLayoutId(),
        name: layout.name == editor.original.name
            ? s.vkCopyName(layout.name)
            : layout.name,
      );
    }
    _vkLibrary.put(layout);
    _vkSaveLibrary();
    _releaseAllInput();
    _vkLatched.clear();
    _vkCloseEditor(
      () => _m.updateOptions(() {
        _vkEditor = null;
        _vkLayoutId = layout.id;
        _vkVisible = true;
      }),
    );
  }

  /// Animates the editor away, then runs [finish] to drop it.
  void _vkCloseEditor(VoidCallback finish) {
    final editor = _vkEditor;
    if (editor == null || editor.closing) return;
    if (editor.trying) {
      finish();
      return;
    }
    _vkChange((e) {
      e
        ..closing = true
        ..onClosed = () {
          if (mounted && _vkEditor == e) finish();
        };
    });
  }

  Future<void> _vkCancel() async {
    final editor = _vkEditor;
    if (editor == null) return;
    if (editor.dirty) {
      final s = S.of(context);
      final discard = await showOUDialog<bool>(
        context,
        builder: (ctx) => ORDialog(
          title: s.vkDiscardTitle,
          width: 340,
          actions: [
            ORButton(
              label: s.vkKeepEditing,
              variant: ORButtonVariant.ghost,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            ORButton(
              key: const ValueKey('vk-discard'),
              label: s.vkDiscard,
              variant: ORButtonVariant.dangerPrimary,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
          child: const SizedBox.shrink(),
        ),
      );
      if (discard != true || !mounted || _vkEditor != editor) return;
    }
    _releaseAllInput();
    _vkLatched.clear();
    _vkCloseEditor(() => _setState(() => _vkEditor = null));
  }

  void _vkSetTrying(bool trying) {
    _releaseAllInput();
    _vkLatched.clear();
    _vkChange((editor) {
      editor
        ..trying = trying
        ..picker = null;
    });
  }

  /// Everything the editor draws over the stage.
  List<Widget> _vkEditorLayer(BuildContext context, Rect area) {
    final editor = _vkEditor!;
    final s = S.of(context);
    final pad = MediaQuery.paddingOf(context);
    if (editor.trying) {
      return [
        Positioned(
          top: pad.top + ORSpace.sm,
          left: 0,
          right: 0,
          child: Center(
            child: _VKBar(
              children: [
                const SizedBox(width: 6),
                const Icon(
                  AppIcons.play,
                  size: 16,
                  color: Colors.white,
                ),
                Text(
                  s.vkTrying,
                  style: context.or.text.caption.copyWith(color: Colors.white),
                ),
                _VKButton(
                  key: const ValueKey('vk-back-to-edit'),
                  label: s.vkBackToEdit,
                  filled: true,
                  onPressed: () => _vkSetTrying(false),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    editor.portrait = !_landscapeNow;
    final layout = editor.view;
    final selection = editor.selection;
    final panelWidth = math.min(300.0, area.width * 0.44);
    final panelOnLeft = selection != null && selection.cx > 0.55;
    final barHeight = 44.0;
    // Narrow (portrait) screens get icon buttons in the top bar.
    final compact = area.width < 560;
    final top = pad.top + ORSpace.xs;
    final panelTop = top + barHeight + ORSpace.xs;
    final sheetHeight = math.min(
      340.0,
      math.max(0.0, (area.bottom - panelTop) * 0.6),
    );

    Widget editable(VKControl control) {
      final origin = _vkOrigin(control, area);
      final selected = control.id == editor.selected;
      final face = IgnorePointer(
        child: Opacity(
          opacity: control.type == VKType.handle ? 1 : math.max(_vkOpacity, .7),
          child: _vkFace(context, control, live: false),
        ),
      );
      return Positioned(
        key: ValueKey('vk-edit-${control.id}'),
        left: origin.dx - 6,
        top: origin.dy - 6,
        // Raw pointer events: the control follows the finger from the first
        // pixel, with no drag slop and no snapping.
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            final e = _vkEditor;
            if (e == null || e.dragPointer != null) return;
            e.dragPointer = event.pointer;
            e.dragTravel = 0;
            _vkChange((e) => e.selected = control.id);
          },
          onPointerMove: (event) {
            final e = _vkEditor;
            if (e == null || e.dragPointer != event.pointer) return;
            final current = e.selection;
            if (current == null || current.id != control.id) return;
            if (e.dragTravel < 4 && e.dragTravel + event.delta.distance >= 4) {
              e.checkpoint();
            }
            e.dragTravel += event.delta.distance;
            if (e.dragTravel < 4) return;
            final box = _vkAreaFor(current, area);
            final center =
                Offset(
                  box.left + current.cx * box.width,
                  box.top + current.cy * box.height,
                ) +
                event.delta;
            _vkChange(
              (e) => e.replace(
                current.copyWith(
                  cx: _vkClampCenter(
                    center.dx - box.left,
                    box.width,
                    current.width,
                  ),
                  cy: _vkClampCenter(
                    center.dy - box.top,
                    box.height,
                    current.height,
                  ),
                ),
              ),
            );
          },
          onPointerUp: (event) {
            final e = _vkEditor;
            if (e == null || e.dragPointer != event.pointer) return;
            e.dragPointer = null;
            if (e.dragTravel < 4) _vkChange((e) => e.panel = 'inspect');
          },
          onPointerCancel: (event) {
            final e = _vkEditor;
            if (e?.dragPointer == event.pointer) e!.dragPointer = null;
          },
          child: Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(
                math.min(control.width, control.height) / 2 + 4,
              ),
              color: selected
                  ? context.or.colors.accent.withValues(alpha: 0.16)
                  : null,
              border: Border.all(
                color: selected ? context.or.colors.accent : Colors.transparent,
                width: 2,
                strokeAlign: BorderSide.strokeAlignInside,
              ),
            ),
            child: face,
          ),
        ),
      );
    }

    final children = <Widget>[
      // Lightly dim the picture so the layout can be lined up with what is on
      // screen; a tap on empty space deselects.
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _vkChange((e) {
            e.selected = null;
            if (e.panel == 'inspect') e.panel = null;
          }),
          child: const ColoredBox(color: Color(0x33000000)),
        ),
      ),
      for (final control in layout.controls) editable(control),
    ];

    if (selection != null) {
      final origin = _vkOrigin(selection, area);
      // Resize handle on the bottom-right corner.
      if (selection.type.resizable) {
        children.add(
          Positioned(
            key: const ValueKey('vk-resize'),
            left: origin.dx + selection.width - 8,
            top: origin.dy + selection.height - 8,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (_) => _vkChange((e) => e.checkpoint()),
              onPointerMove: (event) {
                final current = _vkEditor?.selection;
                if (current == null) return;
                final base = current.baseSize;
                final next =
                    current.scale +
                    (event.delta.dx + event.delta.dy) /
                        (base.width + base.height);
                _vkChange(
                  (e) => e.replace(
                    current.copyWith(
                      scale: next.clamp(VKControl.minScale, VKControl.maxScale),
                    ),
                  ),
                );
              },
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: context.or.colors.accent,
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: const Icon(
                  AppIcons.openInFull,
                  size: 11,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        );
      }
      // Quick actions above the selection, or below it when the portrait sheet
      // at the top would cover them.
      final above = math.max(top + barHeight + 4, origin.dy - 46);
      final covered =
          compact &&
          editor.panel == 'inspect' &&
          selection.cy > 0.5 &&
          above < panelTop + sheetHeight;
      children.add(
        Positioned(
          left: origin.dx.clamp(
            area.left,
            math.max(area.left, area.right - 130),
          ),
          top: covered ? origin.dy + selection.height + 16 : above,
          child: _VKBar(
            children: [
              if (selection.type == VKType.key ||
                  selection.type == VKType.combo ||
                  selection.type == VKType.mouse)
                _VKIcon(
                  key: const ValueKey('vk-rebind'),
                  icon: AppIcons.swapHoriz,
                  tooltip: s.vkChange,
                  onPressed: () => _vkChange((e) => e.picker = (adding: null)),
                ),
              if (selection.type.deletable) ...[
                _VKIcon(
                  icon: AppIcons.copy,
                  tooltip: s.vkLayoutAction('duplicate'),
                  onPressed: () => _vkDuplicate(selection),
                ),
                _VKIcon(
                  key: const ValueKey('vk-delete'),
                  icon: AppIcons.delete,
                  tooltip: s.delete,
                  color: const Color(0xFFFF8A80),
                  onPressed: () => _vkDelete(selection),
                ),
              ],
            ],
          ),
        ),
      );
    }

    // Top bar.
    void togglePalette() => _vkChange((e) {
      e.panel = e.panel == 'add' ? null : 'add';
      e.selected = null;
    });
    children.add(
      Positioned(
        top: top,
        left: area.left + ORSpace.sm,
        right: math.max(
          ORSpace.sm,
          MediaQuery.sizeOf(context).width - area.right + ORSpace.sm,
        ),
        child: _Reveal(
          offset: const Offset(0, -0.8),
          child: _VKBar(
            stretch: true,
            children: [
              _VKIcon(
                key: const ValueKey('vk-cancel'),
                icon: AppIcons.close,
                tooltip: s.cancel,
                onPressed: _vkCancel,
              ),
              Expanded(
                child: ORPressable(
                  key: const ValueKey('vk-rename'),
                  onTap: _vkRename,
                  semanticLabel: s.vkLayoutName,
                  builder: (context, state) => Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      children: [
                        Flexible(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                layout.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.or.text.bodyStrong.copyWith(
                                  color: state.pressed
                                      ? _Glass.secondary
                                      : Colors.white,
                                  height: compact ? 1.15 : null,
                                ),
                              ),
                              // Narrow bars stack the tag under the name.
                              if (compact)
                                Text(
                                  key: const ValueKey('vk-orientation'),
                                  s.vkOrientation(portrait: editor.portrait),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.or.text.caption.copyWith(
                                    color: _Glass.secondary,
                                    fontSize: 11,
                                    height: 1.15,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (!compact) ...[
                          const SizedBox(width: 5),
                          Icon(
                            AppIcons.edit,
                            size: 14,
                            color: _Glass.tertiary,
                          ),
                          const SizedBox(width: 8),
                          // Which orientation's arrangement is being edited.
                          Container(
                            key: const ValueKey('vk-orientation'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(ORRadius.pill),
                            ),
                            child: Text(
                              s.vkOrientation(portrait: editor.portrait),
                              style: context.or.text.caption.copyWith(
                                color: _Glass.secondary,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ],
                        if (editor.dirty) ...[
                          const SizedBox(width: 8),
                          Tooltip(
                            message: s.vkUnsaved,
                            child: Container(
                              width: 7,
                              height: 7,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: Color(0xFFFFB74D),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (compact)
                _VKIcon(
                  key: const ValueKey('vk-add'),
                  icon: AppIcons.add,
                  tooltip: s.vkAdd,
                  onPressed: togglePalette,
                )
              else
                _VKButton(
                  key: const ValueKey('vk-add'),
                  icon: AppIcons.add,
                  label: s.vkAdd,
                  onPressed: togglePalette,
                ),
              _VKIcon(
                key: const ValueKey('vk-undo'),
                icon: AppIcons.undo,
                tooltip: s.vkUndo,
                onPressed: editor.canUndo
                    ? () => _vkChange((e) => e.undo())
                    : null,
              ),
              _VKIcon(
                key: const ValueKey('vk-redo'),
                icon: AppIcons.redo,
                tooltip: s.vkRedo,
                onPressed: editor.canRedo
                    ? () => _vkChange((e) => e.redo())
                    : null,
              ),
              if (compact)
                _VKIcon(
                  key: const ValueKey('vk-try'),
                  icon: AppIcons.play,
                  tooltip: s.vkTry,
                  onPressed: () => _vkSetTrying(true),
                )
              else
                _VKButton(
                  key: const ValueKey('vk-try'),
                  icon: AppIcons.play,
                  label: s.vkTry,
                  onPressed: () => _vkSetTrying(true),
                ),
              _VKButton(
                key: const ValueKey('vk-save'),
                label: s.save,
                filled: true,
                onPressed: _vkSave,
              ),
            ],
          ),
        ),
      ),
    );

    // Side panel: slides in from its side and back out.
    // Narrow (portrait) screens get a full-width sheet at the end away from the
    // selected control, and it steps aside for the key picker.
    final showPanel =
        (editor.panel == 'add' ||
            (editor.panel == 'inspect' && selection != null)) &&
        !(compact && editor.picker != null);
    if (showPanel) {
      editor
        ..panelOnLeft = panelOnLeft && editor.panel != 'add'
        // Stay put during a drag so the sheet never jumps under the finger.
        ..panelOnTop = editor.dragPointer != null
            ? editor.panelOnTop
            : editor.panel != 'add' && selection!.cy > 0.5;
    }
    final onLeft = editor.panelOnLeft;
    final onTop = editor.panelOnTop;
    Widget place(Widget panel) => compact
        ? Align(
            key: panel.key,
            alignment: onTop ? Alignment.topCenter : Alignment.bottomCenter,
            child: panel,
          )
        : panel;
    children.add(
      Positioned(
        top: !compact || onTop ? panelTop : null,
        bottom: compact && onTop ? null : ORSpace.sm,
        height: compact ? sheetHeight : null,
        left: compact || onLeft ? area.left + ORSpace.sm : null,
        right: !compact && onLeft
            ? null
            : MediaQuery.sizeOf(context).width - area.right + ORSpace.sm,
        width: compact ? null : panelWidth,
        child: _switcher(
          from: compact
              ? Offset(0, onTop ? -0.25 : 0.25)
              : Offset(onLeft ? -0.25 : 0.25, 0),
          child: !showPanel
              ? const SizedBox.shrink()
              : place(
                  editor.panel == 'add'
                      ? _VKPalette(key: const ValueKey('add'), session: this)
                      : _VKInspector(
                          key: const ValueKey('inspect'),
                          session: this,
                          control: selection!,
                          compact: compact,
                        ),
                ),
        ),
      ),
    );

    // Key picker: rises from the bottom and sinks back.
    final picking = editor.picker;
    final pickType = picking == null ? null : picking.adding ?? selection?.type;
    children.add(
      Positioned(
        left: area.left,
        right: MediaQuery.sizeOf(context).width - area.right,
        bottom: 0,
        height: math.min(area.height * 0.66, 330),
        child: _switcher(
          from: const Offset(0, 0.35),
          child: picking == null || pickType == null
              ? const SizedBox.shrink()
              : _VKPicker(
                  key: ValueKey('vk-picker-$pickType'),
                  type: pickType,
                  mac: _remoteIsMac,
                  initial: picking.adding == null
                      ? selection?.inputs ?? const []
                      : const [],
                  onCancel: () => _vkChange((e) => e.picker = null),
                  onDone: (inputs) {
                    if (picking.adding case final adding?) {
                      _vkAdd(adding, inputs);
                    } else if (selection != null) {
                      _vkChange((e) {
                        e.checkpoint();
                        e.replace(selection.copyWith(inputs: inputs));
                        e.picker = null;
                      });
                    }
                  },
                ),
        ),
      ),
    );
    // The whole editor fades in, and out again before it closes.
    return [
      Positioned.fill(
        child: IgnorePointer(
          ignoring: editor.closing,
          child: _Reveal(
            shown: !editor.closing,
            onDismissed: () => editor.onClosed?.call(),
            child: Stack(children: children),
          ),
        ),
      ),
    ];
  }
}

/// Slides a panel in from [from] (a fraction of its size) and fades it, and
/// plays the reverse when it is replaced by an empty box.
Widget _switcher({required Offset from, required Widget child}) =>
    AnimatedSwitcher(
      duration: const Duration(milliseconds: 240),
      reverseDuration: const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (current, previous) =>
          Stack(fit: StackFit.expand, children: [...previous, ?current]),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: Tween(begin: from, end: Offset.zero).animate(animation),
          child: child,
        ),
      ),
      child: child,
    );

/// Side panel listing the controls that can be added.
class _VKPalette extends StatelessWidget {
  const _VKPalette({super.key, required this.session});
  final _PhoneSessionPageState session;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    const icons = {
      VKType.key: AppIcons.keyboard,
      VKType.combo: AppIcons.addBox,
      VKType.mouse: AppIcons.mouse,
      VKType.mousePair: AppIcons.spaceBar,
      VKType.wheel: AppIcons.unfoldMore,
      VKType.dpad: AppIcons.gamepad,
      VKType.cursor: AppIcons.click,
    };
    return _VKPanel(
      title: s.vkAdd,
      onClose: () => session._vkChange((e) => e.panel = null),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
          child: Text(
            s.vkAddHint,
            style: context.or.text.caption.copyWith(color: _Glass.secondary),
          ),
        ),
        LayoutBuilder(
          builder: (context, box) {
            // Side panel: three across. Portrait sheet: four.
            final columns = box.maxWidth > 300 ? 4 : 3;
            final size = (box.maxWidth - 8 * (columns - 1)) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final type in VKType.addable)
                  KeyedSubtree(
                    key: ValueKey('vk-palette-${type.name}'),
                    child: ORActionTile(
                      icon: icons[type]!,
                      label: s.vkTypeName(type),
                      size: size,
                      onTap: () {
                        if (type == VKType.key ||
                            type == VKType.combo ||
                            type == VKType.mouse) {
                          session._vkChange((e) => e.picker = (adding: type));
                        } else {
                          session._vkAdd(type);
                        }
                      },
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

/// Side panel with the selected control's settings.
class _VKInspector extends StatelessWidget {
  const _VKInspector({
    super.key,
    required this.session,
    required this.control,
    required this.compact,
  });
  final _PhoneSessionPageState session;
  final VKControl control;

  /// Portrait sheet: duplicate and delete stay in the quick actions beside
  /// the control, so the sheet is short enough not to cover it.
  final bool compact;

  void _edit(VKControl next, {bool checkpoint = true}) =>
      session._vkChange((e) {
        if (checkpoint) e.checkpoint();
        e.replace(next);
      });

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final bindable =
        control.type == VKType.key ||
        control.type == VKType.combo ||
        control.type == VKType.mouse;
    return _VKPanel(
      title: s.vkTypeName(control.type),
      onClose: () => session._vkChange((e) => e.panel = null),
      children: [
        if (bindable) ...[
          _VKGroup([
            _VKRow(
              key: const ValueKey('vk-binding'),
              title: s.vkBinding,
              value: session._vkCap(control.copyWith(clearLabel: true), s),
              onTap: () => session._vkChange((e) => e.picker = (adding: null)),
            ),
          ]),
          _VKLabel(s.vkTrigger),
          ORSegmented<VKTrigger>(
            value: control.trigger,
            segments: [
              for (final trigger in VKTrigger.values)
                ORSegment(value: trigger, label: s.vkTriggerName(trigger)),
            ],
            onChanged: (trigger) => _edit(control.copyWith(trigger: trigger)),
          ),
        ],
        if (control.type == VKType.dpad) ...[
          _VKLabel(s.vkDpadKeys),
          ORSegmented<VKDpad>(
            value: control.dpad,
            segments: [
              ORSegment(value: VKDpad.wasd, label: 'WASD'),
              ORSegment(value: VKDpad.arrows, label: s.vkArrowKeys),
            ],
            onChanged: (dpad) => _edit(control.copyWith(dpad: dpad)),
          ),
        ],
        if (control.type.resizable) ...[
          _VKLabel(s.vkSize),
          _VKGroup([
            Row(
              children: [
                Expanded(
                  child: ORSlider(
                    key: const ValueKey('vk-size'),
                    min: VKControl.minScale,
                    max: VKControl.maxScale,
                    value: control.scale,
                    semanticLabel: s.vkSize,
                    onChanged: (scale) {
                      final editor = session._vkEditor;
                      final first = editor != null && !editor.sliding;
                      editor?.sliding = true;
                      _edit(control.copyWith(scale: scale), checkpoint: first);
                    },
                    onChangeEnd: (_) => session._vkEditor?.sliding = false,
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 36,
                  child: Text(
                    '${control.scale.toStringAsFixed(1)}×',
                    textAlign: TextAlign.end,
                    style: t.label.copyWith(color: _Glass.secondary),
                  ),
                ),
              ],
            ),
          ], padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
        ],
        if (bindable) ...[
          _VKLabel(s.vkLabel),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(ORRadius.lg + 2),
            ),
            child: TextFormField(
              key: ValueKey('vk-label-${control.id}'),
              initialValue: control.label ?? '',
              maxLength: 12,
              style: t.body.copyWith(color: Colors.white),
              cursorColor: context.or.colors.accent,
              decoration: InputDecoration(
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                hintText: s.vkLabelHint,
                hintStyle: t.body.copyWith(color: _Glass.tertiary),
                counterText: '',
              ),
              onChanged: (text) => _edit(
                text.trim().isEmpty
                    ? control.copyWith(clearLabel: true)
                    : control.copyWith(label: text.trim()),
                checkpoint: false,
              ),
            ),
          ),
        ],
        if (control.type == VKType.handle)
          Padding(
            padding: const EdgeInsets.all(4),
            child: Text(
              s.vkHandleHint,
              style: t.caption.copyWith(color: _Glass.secondary),
            ),
          ),
        if (control.type.deletable && !compact) ...[
          const SizedBox(height: ORSpace.md),
          _VKGroup([
            _VKRow(
              title: s.vkLayoutAction('duplicate'),
              icon: AppIcons.copy,
              trailing: const SizedBox.shrink(),
              onTap: () => session._vkDuplicate(control),
            ),
            ORPressable(
              onTap: () => session._vkDelete(control),
              semanticLabel: s.delete,
              builder: (context, state) => ColoredBox(
                color: state.pressed ? Colors.white10 : Colors.transparent,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: ORSpace.md),
                    child: Row(
                      children: [
                        const Icon(
                          AppIcons.delete,
                          size: 20,
                          color: Color(0xFFFF6B6B),
                        ),
                        const SizedBox(width: ORSpace.sm),
                        Text(
                          s.delete,
                          style: t.body.copyWith(
                            color: const Color(0xFFFF6B6B),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ]),
        ],
      ],
    );
  }
}

/// Bottom sheet with a real keyboard layout for choosing keys.
class _VKPicker extends StatefulWidget {
  const _VKPicker({
    super.key,
    required this.type,
    required this.mac,
    required this.initial,
    required this.onDone,
    required this.onCancel,
  });
  final VKType type;
  final bool mac;
  final List<String> initial;
  final ValueChanged<List<String>> onDone;
  final VoidCallback onCancel;

  @override
  State<_VKPicker> createState() => _VKPickerState();
}

class _VKPickerState extends State<_VKPicker> {
  late final _chosen = [...widget.initial];
  late int _tab = widget.type == VKType.mouse ? 3 : 0;

  bool get _combo => widget.type == VKType.combo;

  void _choose(String input) {
    if (!_combo) {
      widget.onDone([input]);
      return;
    }
    setState(() {
      if (!_chosen.remove(input) && _chosen.length < 4) _chosen.add(input);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final accent = context.or.colors.accent;
    String name(String input) => vkInputLabel(
      input,
      mac: widget.mac,
      left: s.vkMouseName(0),
      right: s.vkMouseName(2),
      middle: s.vkMouseName(1),
    );
    final tabs = [
      if (widget.type != VKType.mouse) ...[
        (0, s.vkMainKeys),
        (1, s.vkNavKeys),
        (2, s.vkNumpad),
      ],
      if (widget.type != VKType.key) (3, s.vkMouseKeys),
    ];

    Widget key(String input, {double flex = 1}) {
      final index = _chosen.indexOf(input);
      final selected = index >= 0;
      return Expanded(
        flex: (flex * 10).round(),
        child: Padding(
          padding: const EdgeInsets.all(2.5),
          child: ORPressable(
            key: ValueKey('vk-key-$input'),
            onTap: () => _choose(input),
            semanticLabel: name(input),
            builder: (context, state) => AnimatedContainer(
              duration: ORMotion.fast,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: selected
                    ? accent
                    : Colors.white.withValues(
                        alpha: state.pressed ? 0.24 : 0.1,
                      ),
                borderRadius: BorderRadius.circular(7),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    _combo && selected
                        ? '${index + 1} · ${name(input)}'
                        : name(input),
                    style: t.caption.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    double flexOf(String code) => switch (code) {
      'Space' => 5,
      'Backspace' || 'Enter' || 'CapsLock' => 1.8,
      'ShiftLeft' || 'ShiftRight' => 2.2,
      'Tab' || 'Backslash' => 1.4,
      _ => 1,
    };

    final rows = switch (_tab) {
      0 => vkMainRows,
      1 => vkNavigationRows,
      2 => vkNumpadRows,
      _ => [vkMouseInputs],
    };
    final keyboard = Column(
      children: [
        for (final row in rows)
          Expanded(
            child: Row(
              children: [
                if (_tab != 0) const Spacer(flex: 10),
                for (final code in row)
                  if (!widget.mac || !vkWindowsOnlyKeys.contains(code))
                    key(code, flex: _tab == 0 ? flexOf(code) : 1.6),
                if (_tab != 0) const Spacer(flex: 10),
              ],
            ),
          ),
      ],
    );

    return _VKGlass(
      key: const ValueKey('vk-picker'),
      radius: const BorderRadius.vertical(top: Radius.circular(ORRadius.xl)),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        children: [
          Row(
            children: [
              Text(
                _combo ? s.vkPickCombo : s.vkPickKey,
                style: t.bodyStrong.copyWith(color: Colors.white),
              ),
              const SizedBox(width: ORSpace.sm),
              Expanded(
                child: _combo
                    ? Text(
                        _chosen.isEmpty ? '' : _chosen.map(name).join(' + '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.body.copyWith(color: accent),
                      )
                    : const SizedBox.shrink(),
              ),
              _VKButton(label: s.cancel, onPressed: widget.onCancel),
              if (_combo) ...[
                const SizedBox(width: 6),
                _VKButton(
                  label: s.vkClear,
                  onPressed: _chosen.isEmpty
                      ? null
                      : () => setState(_chosen.clear),
                ),
                const SizedBox(width: 6),
                _VKButton(
                  key: const ValueKey('vk-picker-done'),
                  label: s.done,
                  filled: true,
                  onPressed: _chosen.length >= 2
                      ? () => widget.onDone([..._chosen])
                      : null,
                ),
              ],
            ],
          ),
          if (tabs.length > 1) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: tabs.length * 96.0,
                child: ORSegmented<int>(
                  value: _tab,
                  segments: [
                    for (final (index, label) in tabs)
                      ORSegment(value: index, label: label),
                  ],
                  onChanged: (tab) => setState(() => _tab = tab),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Expanded(child: keyboard),
        ],
      ),
    );
  }
}

/// Normalized center for a control of [size] dragged to [at] along an axis
/// of [extent], kept where the whole control stays on screen.
double _vkClampCenter(double at, double extent, double size) {
  if (extent <= 0) return 0.5;
  final half = (size / 2 / extent).clamp(0.0, 0.5);
  return (at / extent).clamp(half, 1 - half);
}
