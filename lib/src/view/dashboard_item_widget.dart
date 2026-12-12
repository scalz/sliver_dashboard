import 'dart:async' show unawaited;

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:sliver_dashboard/src/controller/dashboard_controller_interface.dart'
    show DashboardController;
import 'package:sliver_dashboard/src/controller/dashboard_controller_provider.dart';
import 'package:sliver_dashboard/src/controller/utility.dart';
import 'package:sliver_dashboard/src/models/layout_item.dart';
import 'package:sliver_dashboard/src/view/a11y/dashboard_intents.dart';
import 'package:sliver_dashboard/src/view/a11y/dashboard_shortcuts.dart';
import 'package:sliver_dashboard/src/view/dashboard_configuration.dart';
import 'package:sliver_dashboard/src/view/dashboard_item_wrapper.dart';
import 'package:sliver_dashboard/src/view/dashboard_overlay.dart' show DashboardOverlayProvider;
import 'package:sliver_dashboard/src/view/dashboard_typedefs.dart';
import 'package:sliver_dashboard/src/view/default_colors.dart';
import 'package:sliver_dashboard/src/view/guidance/dashboard_guidance.dart';
import 'package:state_beacon/state_beacon.dart';

/// The pointer ID currently being handled by a focused tile.
///
/// Prevents ancestor host tiles in a NestedDashboard from stealing focus
/// during deepest-first pointer event dispatch.
int? _focusClaimedPointer;

/// Whether the shell of [w] takes the keyboard focus and handles shortcuts.
///
/// Under `NavigationMode.directional`, `FocusableActionDetector`
/// ignores `enabled` for `canRequestFocus`, so the node's own flag cannot say
/// whether the shell is interactive. Every focus decision reads this instead.
bool _isShellInteractive(DashboardItem w) =>
    w.isEditing && (!w.item.isStatic || w.item.isSectionBarrier) && !w.isFeedback;

/// A [CallbackAction] that declines its key when it has nothing to do.
///
/// A plain [CallbackAction] is always enabled, so its shortcut consumes
/// the key even when the callback is a no-op. Disabled, the key falls through
/// to the ancestors' shortcuts (`Escape` reaches the route).
class _GuardedCallbackAction<T extends Intent> extends CallbackAction<T> {
  _GuardedCallbackAction({required this.enabledWhen, required super.onInvoke});

  /// Read at key time: the action is a `State`-lifetime singleton.
  final bool Function() enabledWhen;

  @override
  bool isEnabled(T intent) => enabledWhen();
}

/// A widget that wraps a single dashboard item, handling caching, focus,
/// edit mode interactions, and accessibility.
///
/// This widget is the "smart wrapper" for the user's content. Its primary responsibilities are:
/// 1. **Performance:** It caches the user's content widget (built via [itemBuilder])
///    and wraps it in a [RepaintBoundary].
/// 2. **Interaction:** It handles focus traversal and visual highlighting via [itemStyle].
/// 3. **Accessibility:** It maps keyboard shortcuts (Arrows, Space, Enter) to
///    controller actions (Move, Grab, Drop).
/// 4. **Edit Mode:** It displays resize handles when [isEditing] is true.
class DashboardItem extends StatefulWidget {
  /// Creates a [DashboardItem].
  const DashboardItem({
    required this.item,
    required this.isEditing,
    this.itemBuilder,
    this.itemLayoutBuilder,
    this.itemBreakpointBuilder,
    this.breakpointResolver,
    this.itemWidth,
    this.itemHeight,
    this.slotCount,
    this.itemStyle = DashboardItemStyle.defaultStyle,
    this.isFeedback = false,
    super.key,
  }) : assert(
          (itemBuilder != null ? 1 : 0) +
                  (itemLayoutBuilder != null ? 1 : 0) +
                  (itemBreakpointBuilder != null && breakpointResolver != null ? 1 : 0) ==
              1,
          'Provide exactly one builder configuration: itemBuilder, itemLayoutBuilder, or both itemBreakpointBuilder and breakpointResolver.',
        );

  /// The data model representing this item's position and dimensions.
  final LayoutItem item;

  /// Whether the dashboard is in edit mode (showing resize handles).
  final bool isEditing;

  /// A static builder that creates the widget for a dashboard item.
  ///
  /// Highly optimized; completely prevents widget subtree rebuilds during window resizing
  /// or visual dragging when grid coordinates remain unchanged.
  final DashboardItemBuilder? itemBuilder;

  /// A layout-aware builder that provides live physical pixel dimensions.
  ///
  /// Rebuilds continuously as the physical bounds are adjusted, enabling sub-pixel responsiveness
  /// and continuous visual updates during resizing.
  final DashboardItemLayoutBuilder? itemLayoutBuilder;

  /// A breakpoint-aware builder that reconstructs its subtree selectively based on a resolved state.
  ///
  /// Rebuilds only when the layout state returned by [breakpointResolver] transitions,
  /// shielding complex downstream subtrees from redundant build passes during resizing.
  final DashboardItemBreakpointBuilder? itemBreakpointBuilder;

  /// Maps the item's live physical pixel dimensions to a developer-defined layout state.
  ///
  /// Evaluated continuously during resizing when [itemBreakpointBuilder] is provided.
  final DashboardBreakpointResolver? breakpointResolver;

  /// The physical width of this item in pixels, calculated during the build phase.
  ///
  /// This value is non-null only when [trackDimensions] is true (such as when using
  /// [itemLayoutBuilder] or [itemBreakpointBuilder]) to drive layout-aware invalidation.
  final double? itemWidth;

  /// The current slotCount used by the grid.
  final int? slotCount;

  /// The physical height of this item in pixels, calculated during the build phase.
  ///
  /// This value is non-null only when [trackDimensions] is true (such as when using
  /// [itemLayoutBuilder] or [itemBreakpointBuilder]) to drive layout-aware invalidation.
  final double? itemHeight;

  /// Configuration for the visual style (focus border, radius, etc.).
  final DashboardItemStyle itemStyle;

  /// Whether this widget is being rendered as the drag feedback overlay.
  ///
  /// If true, the widget remains visible even if it is the active item,
  /// and keyboard interactions are disabled to prevent conflicts.
  final bool isFeedback;

  /// Whether the item tracks pixel dimension changes to invalidate its cache.
  bool get trackDimensions => itemLayoutBuilder != null || itemBreakpointBuilder != null;

  @override
  State<DashboardItem> createState() => _DashboardItemState();
}

class _DashboardItemState extends State<DashboardItem>
    with AutomaticKeepAliveClientMixin<DashboardItem> {
  // Cache lazy initialization
  Widget? _cachedWidget;
  late int _lastSignature;
  double? _lastWidth;
  double? _lastHeight;
  int? _lastSlotCount;

  bool _isFocused = false;

  /// Keyboard focus of the interaction shell.
  ///
  /// Owned here rather than left to [FocusableActionDetector]'s internal node,
  /// because the tile must be able to TAKE focus on a pointer press.
  late final FocusNode _focusNode = FocusNode(
    debugLabel: 'DashboardItem(${widget.item.id})',
  );

  /// Tracks previous selection state to only release focus on the transition
  /// from selected to empty (preserving keyboard Tab entry into untouched grids).
  bool _wasSelected = false;

  /// Guards [_releaseFocusAfterFrame] against scheduling several callbacks for
  /// the same episode.
  bool _focusReleaseScheduled = false;

  // The collision cascade in LayoutEngine.moveElement can shift
  // hundreds of items' `y` on every drag frame (see moveElement). Since
  // RenderSliverDashboard.performLayout recomputes its visible index range
  // from those positions every frame, items can flicker in and out of the
  // visible+cache window purely due to the cascade, even though their Key
  // and index never change during a single drag. Without keepAlive, each
  // flicker tears the widget down and rebuilds it from scratch
  // (Element.inflateWidget), which is what dominates the CPU profile during
  // a top-of-grid drag.
  //
  // Scope: only the tiles that can actually flicker — the dragged cluster and
  // the ones the cascade is moving (plus a resize ghost's own tile). Retaining
  // every tile mounted during the gesture instead makes the bucket grow with
  // the SCROLL DISTANCE of an autoscroll drag and releases it in one
  // `finalizeTree` at drop; scoped to the cascade, it drains incrementally.
  bool _keepAlive = false;

  @override
  bool get wantKeepAlive => _keepAlive;

  void _updateKeepAlive(bool value) {
    if (_keepAlive == value) return;
    _keepAlive = value;
    updateKeepAlive(); // Notify Flutter to retain this widget in the keep-alive bucket
  }

  @override
  void initState() {
    super.initState();
    // We initialize the tracking variables, but NOT the widget itself.
    // The widget will be built in the build() method where context is valid.
    _lastSignature = widget.item.contentSignature;
    _lastWidth = widget.itemWidth;
    _lastHeight = widget.itemHeight;
    _lastSlotCount = widget.slotCount;
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(DashboardItem oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (_focusNode.hasPrimaryFocus &&
        _isShellInteractive(oldWidget) &&
        !_isShellInteractive(widget)) {
      _handOffShellFocusAfterFrame();
    }

    // PERFORMANCE CRITICAL:
    // We intentionally ignore `widget.builder` changes here.
    // We only invalidate the cache if the item content (w, h, id, static…)
    // changes (checked via signature), or, for the sub-pixel / breakpoint
    // builders, the tracked dimensions do. Edit mode never invalidates it:
    // the chrome lives outside the cache.

    final newSignature = widget.item.contentSignature;
    final signatureChanged = newSignature != _lastSignature;

    // Invalidate cache on dimension changes if sub-pixel or breakpoint builders are active.
    var dimensionsChanged = widget.trackDimensions &&
        (widget.itemWidth != _lastWidth ||
            widget.itemHeight != _lastHeight ||
            widget.slotCount != _lastSlotCount);

    // Breakpoint-only tracking: a dimension change only matters if the
    // RESOLVED breakpoint transitions. Hoisting the resolver comparison here
    // avoids recreating the wrapper widgets on every pixel of a window
    // resize (the inner DashboardBreakpointBuilder already protected the
    // user subtree through element reconciliation, but the per-pixel
    // wrapper churn and inner didUpdateWidget were pure waste). The user
    // builder's width/height arguments are refreshed at each transition —
    // which is already their contract: between transitions the cached
    // subtree keeps the dimensions it was built with.
    if (dimensionsChanged &&
        !signatureChanged &&
        widget.itemBreakpointBuilder != null &&
        widget.itemLayoutBuilder == null &&
        _lastWidth != null &&
        _lastHeight != null &&
        _lastSlotCount != null) {
      final oldBp = widget.breakpointResolver!(
        _lastWidth!,
        _lastHeight!,
        widget.item,
        _lastSlotCount!,
      );
      final newBp = widget.breakpointResolver!(
        widget.itemWidth!,
        widget.itemHeight!,
        widget.item,
        widget.slotCount!,
      );
      if (oldBp == newBp) {
        // Same breakpoint: keep the cached subtree, just record the new
        // dimensions so the next comparison starts from them.
        _lastWidth = widget.itemWidth;
        _lastHeight = widget.itemHeight;
        _lastSlotCount = widget.slotCount;
        dimensionsChanged = false;
      }
    }

    if (signatureChanged || dimensionsChanged) {
      _cachedWidget = null; // Invalidate cache
      _lastSignature = newSignature;
      _lastWidth = widget.itemWidth;
      _lastHeight = widget.itemHeight;
      _lastSlotCount = widget.slotCount;
    }
  }

  /// Helper to announce messages to Screen Readers (TalkBack/VoiceOver).
  void _announce(String message) {
    // Use the old API for older Flutter versions, and ignore the deprecation warning
    // Until we have no other choice to use sendAnnouncement
    // ignore: deprecated_member_use
    SemanticsService.announce(message, Directionality.of(context)).ignore();
  }

  /// Takes keyboard focus on pointer press.
  ///
  /// Deliberately avoids mutating selection, which is handled exclusively by DashboardOverlay.
  /// Skips if a descendant (like an application TextField) already holds focus.
  void _handlePointerDownFocus(PointerDownEvent event) {
    if (_focusClaimedPointer == event.pointer) return;
    if (!_isShellInteractive(widget) || !_focusNode.canRequestFocus) return;
    _focusClaimedPointer = event.pointer;
    if (_focusNode.hasFocus) return;
    _focusNode.requestFocus();
  }

  /// Releases keyboard focus when the selection this item belonged to becomes empty.
  ///
  /// Deferred post-frame to avoid focus mutations during the build phase.
  void _releaseFocusAfterFrame() {
    if (_focusReleaseScheduled) return;
    _focusReleaseScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusReleaseScheduled = false;
      if (!mounted) return;
      final controller = DashboardControllerProvider.of(context);
      if (controller.selectedItemIds.peek().isNotEmpty) return;
      // Only our own node: a descendant (an application text field) that holds
      // the focus must keep it.
      if (_focusNode.hasPrimaryFocus) _focusNode.unfocus();
    });
  }

  /// Moves the focus off a shell that stopped being interactive (edit mode
  /// left, item made static): to its first traversable descendant, else away.
  ///
  /// Under `NavigationMode.directional` the shell stays focusable, so
  /// the framework leaves the focus on a node that is no longer a stop.
  /// Post-frame, so the descendants' own `Focus` widgets are up to date.
  void _handOffShellFocusAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_focusNode.hasPrimaryFocus || _isShellInteractive(widget)) return;
      final target = _focusNode.traversalDescendants.firstOrNull;
      if (target != null) {
        target.requestFocus();
      } else {
        _focusNode.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
      }
    });
  }

  late final Map<Type, Action<Intent>> _actions = <Type, Action<Intent>>{
    DashboardGrabItemIntent: CallbackAction<DashboardGrabItemIntent>(
      onInvoke: (_) {
        if (!widget.isEditing || widget.item.isStatic) return null;
        final controller = DashboardControllerProvider.of(context);
        final guidance = controller.guidance ?? DashboardGuidance.byDefault;
        controller.internal.onDragStart(widget.item.id);
        _announce(guidance.a11yGrab(widget.item.id));
        return null;
      },
    ),
    DashboardDropItemIntent: CallbackAction<DashboardDropItemIntent>(
      onInvoke: (_) {
        final controller = DashboardControllerProvider.of(context);
        if (_isActive(controller)) {
          final guidance = controller.guidance ?? DashboardGuidance.byDefault;
          controller.internal.onDragEnd(widget.item.id);
          _announce(guidance.a11yDrop(widget.item.x, widget.item.y));
        }
        return null;
      },
    ),
    DashboardMoveItemIntent: CallbackAction<DashboardMoveItemIntent>(
      onInvoke: (intent) {
        final controller = DashboardControllerProvider.of(context);
        if (_isActive(controller)) {
          final guidance = controller.guidance ?? DashboardGuidance.byDefault;
          controller.moveActiveItemBy(intent.dx, intent.dy);
          _announce(guidance.a11yMove(widget.item.x + intent.dx, widget.item.y + intent.dy));
        }
        return null;
      },
    ),
    DashboardCancelInteractionIntent: _GuardedCallbackAction<DashboardCancelInteractionIntent>(
      enabledWhen: () {
        final controller = DashboardControllerProvider.of(context);
        return _isActive(controller) || controller.selectedItemIds.peek().isNotEmpty;
      },
      onInvoke: (_) {
        final controller = DashboardControllerProvider.of(context);
        if (_isActive(controller)) {
          final guidance = controller.guidance ?? DashboardGuidance.byDefault;
          controller.cancelInteraction();
          _announce(guidance.a11yCancel);
        } else {
          controller.clearSelection();
        }
        return null;
      },
    ),
    DashboardDeleteItemIntent: CallbackAction<DashboardDeleteItemIntent>(
      onInvoke: (intent) {
        if (!widget.isEditing) return null;
        final controller = DashboardControllerProvider.of(context);
        final overlay = DashboardOverlayProvider.maybeOf(context);
        final selectedIds = controller.selectedItemIds.peek();
        final idsToDelete = !intent.onlyThisItem && selectedIds.contains(widget.item.id)
            ? selectedIds
            : {widget.item.id};

        final itemsToDelete = controller.layout
            .peek()
            .where((i) => idsToDelete.contains(i.id) && (!i.isStatic || i.isSectionBarrier))
            .toList();

        if (itemsToDelete.isEmpty) return null;

        void executeDeletion() {
          controller.removeItems(itemsToDelete.map((e) => e.id).toList());
          overlay?.onItemsDeleted?.call(itemsToDelete);
          final guidance = controller.guidance ?? DashboardGuidance.byDefault;
          _announce(guidance.a11yDelete(itemsToDelete.length));
        }

        final willDelete = overlay?.onWillDelete;
        if (willDelete != null) {
          unawaited(() async {
            final approved = await willDelete(itemsToDelete);
            if (approved) executeDeletion();
          }());
        } else {
          executeDeletion();
        }
        return null;
      },
    ),
    DashboardSelectAllIntent: CallbackAction<DashboardSelectAllIntent>(
      onInvoke: (_) {
        if (!widget.isEditing) return null;
        final controller = DashboardControllerProvider.of(context);
        final nonStaticIds = controller.layout
            .peek()
            .where((i) => !i.isStatic || i.isSectionBarrier)
            .map((i) => i.id)
            .toSet();
        if (nonStaticIds.isEmpty) return null;
        controller.selectedItemIds.value = nonStaticIds;
        final guidance = controller.guidance ?? DashboardGuidance.byDefault;
        _announce(guidance.a11ySelectAll(nonStaticIds.length));
        return null;
      },
    ),
    DashboardDuplicateItemIntent: CallbackAction<DashboardDuplicateItemIntent>(
      onInvoke: (intent) {
        if (!widget.isEditing) return null;
        final controller = DashboardControllerProvider.of(context);
        final overlay = DashboardOverlayProvider.maybeOf(context);
        final cloneCallback = overlay?.onCloneRequested;
        if (cloneCallback == null) return null;

        final selectedIds = controller.selectedItemIds.peek();
        final idsToDuplicate = !intent.onlyThisItem && selectedIds.contains(widget.item.id)
            ? selectedIds
            : {widget.item.id};

        final itemsToDuplicate = controller.layout
            .peek()
            .where((i) => idsToDuplicate.contains(i.id) && (!i.isStatic || i.isSectionBarrier))
            .toList();

        if (itemsToDuplicate.isEmpty) return null;

        final newItems = <LayoutItem>[];
        for (final item in itemsToDuplicate) {
          final clone = cloneCallback(item, controller);
          if (clone != null && !controller.layout.peek().any((i) => i.id == clone.id)) {
            newItems.add(clone.copyWith(x: item.x, y: item.y, moved: false));
          }
        }

        if (newItems.isNotEmpty) {
          controller.addItems(newItems);
          controller.selectedItemIds.value = {for (final i in newItems) i.id};
          final guidance = controller.guidance ?? DashboardGuidance.byDefault;
          _announce(guidance.a11yDuplicate(newItems.length));
        }
        return null;
      },
    ),
    DashboardUndoIntent: _GuardedCallbackAction<DashboardUndoIntent>(
      enabledWhen: () => DashboardControllerProvider.of(context).canUndo.peek(),
      onInvoke: (_) {
        DashboardControllerProvider.of(context).undo().ignore();
        return null;
      },
    ),
    DashboardRedoIntent: _GuardedCallbackAction<DashboardRedoIntent>(
      enabledWhen: () => DashboardControllerProvider.of(context).canRedo.peek(),
      onInvoke: (_) {
        DashboardControllerProvider.of(context).redo().ignore();
        return null;
      },
    ),
  };

  DashboardShortcuts? _shortcutsConfigCacheKey;
  late Map<ShortcutActivator, Intent> _activeShortcuts;
  late Map<ShortcutActivator, Intent> _idleShortcuts;

  bool _isActive(DashboardController controller) =>
      controller.isDragging.peek() && controller.selectedItemIds.peek().contains(widget.item.id);

  Map<ShortcutActivator, Intent> _shortcutsFor(
    DashboardShortcuts config, {
    required bool isActive,
  }) {
    if (!identical(_shortcutsConfigCacheKey, config)) {
      _shortcutsConfigCacheKey = config;
      _activeShortcuts = <ShortcutActivator, Intent>{
        for (final key in config.drop) key: const DashboardDropItemIntent(),
        for (final key in config.cancel) key: const DashboardCancelInteractionIntent(),
        for (final key in config.moveUp) key: const DashboardMoveItemIntent(0, -1),
        for (final key in config.moveDown) key: const DashboardMoveItemIntent(0, 1),
        for (final key in config.moveLeft) key: const DashboardMoveItemIntent(-1, 0),
        for (final key in config.moveRight) key: const DashboardMoveItemIntent(1, 0),
      };
      _idleShortcuts = <ShortcutActivator, Intent>{
        for (final key in config.grab) key: const DashboardGrabItemIntent(),
        for (final key in config.delete) key: const DashboardDeleteItemIntent(),
        for (final key in config.selectAll) key: const DashboardSelectAllIntent(),
        for (final key in config.duplicate) key: const DashboardDuplicateItemIntent(),
        for (final key in config.undo) key: const DashboardUndoIntent(),
        for (final key in config.redo) key: const DashboardRedoIntent(),
        for (final key in config.cancel) key: const DashboardCancelInteractionIntent(),
      };
    }
    return isActive ? _activeShortcuts : _idleShortcuts;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // Lazy initialization: build the cache only when needed.
    // This solves the "dependOnInheritedWidget" error because 'context'
    // is fully initialized at this point.

    final controller = DashboardControllerProvider.of(context);

    final guidance = controller.guidance ?? DashboardGuidance.byDefault;
    final shortcutsConfig = controller.shortcuts ?? DashboardShortcuts.defaultShortcuts;

    // 1. Build or retrieve cached user content
    // We wrap it in RepaintBoundary here to ensure the heavy subtree isn't repainted
    // when we just change the border color or focus state.
    _cachedWidget ??= RepaintBoundary(
      child: widget.itemBreakpointBuilder != null
          ? DashboardBreakpointBuilder<dynamic>(
              width: widget.itemWidth!,
              height: widget.itemHeight!,
              item: widget.item,
              resolver: (w, h) => widget.breakpointResolver!(w, h, widget.item, widget.slotCount!),
              builder: (context, item, breakpoint, w, h) {
                return widget.itemBreakpointBuilder!(
                  context,
                  item,
                  breakpoint,
                  w,
                  h,
                  widget.slotCount!,
                );
              },
            )
          : widget.itemLayoutBuilder != null
              ? widget.itemLayoutBuilder!(
                  context,
                  widget.item,
                  widget.itemWidth!,
                  widget.itemHeight!,
                  widget.slotCount!,
                )
              : widget.itemBuilder!(context, widget.item),
    );

    // Watch Selection State
    final selectedIds = controller.selectedItemIds.watch(context);
    final isSelected = selectedIds.contains(widget.item.id);

    // Watch Dragging State
    final isDragging = controller.isDragging.watch(context);

    // Active means "Part of the group being dragged"
    final isActive = isDragging && isSelected;

    // Displaced items are secondary cards pushed by a collision cascade during drag.
    final isDisplaced = isDragging && !isSelected && !widget.isFeedback && widget.item.moved;

    // Nested grids (subGridDynamic): highlight this item while it is armed as
    // a dynamic nested-grid host. Watching here only rebuilds the light item
    // shells; the heavy content stays cached behind its RepaintBoundary.
    final isNestHovered = controller.internal.hoveredNestTargetId.watch(context) == widget.item.id;

    // Fluid resize: this tile is being previewed at raw pixel size by the
    // overlay, so its slot must read as the snap-target placeholder — the
    // hole plus the background painter's fill, exactly like a drag.
    // Deliberately watching the COARSE beacon: it transitions twice per
    // gesture, never per pointer event (that is `resizeGhostRect`, which only
    // the ghost reads).
    final isResizeGhost =
        !widget.isFeedback && controller.internal.resizeGhostId.watch(context) == widget.item.id;

    // Scoped keep-alive: retain only the dragged cluster and displaced tiles
    // to prevent unmount thrashing during collision cascades. The resized tile
    // joins them: it must not be torn down mid-gesture, or it takes its
    // FocusNode with it (see the Item Persistence rule).
    _updateKeepAlive(isResizeGhost || (isDragging && (isSelected || widget.item.moved)));

    // Release focus when transitioning from selected to an empty selection.
    if (_wasSelected && !isSelected && selectedIds.isEmpty && _focusNode.hasPrimaryFocus) {
      _releaseFocusAfterFrame();
    }
    _wasSelected = isSelected;

    final semanticLabel = 'Item ${widget.item.id}, Row ${widget.item.y}, Column ${widget.item.x}';

    // Focus order ensures Tab navigation follows the grid (Row-major)
    final focusOrder = (widget.item.y * 10000 + widget.item.x).toDouble();
    final style = widget.itemStyle;

    final shortcuts = _shortcutsFor(shortcutsConfig, isActive: isActive);
    final interactive = _isShellInteractive(widget);

    final decoration = _resolveDecoration(
      style: style,
      isNestHovered: isNestHovered,
      isDisplaced: isDisplaced,
      isEditing: widget.isEditing,
      isFocused: _isFocused,
      isSelected: isSelected,
      isActive: isActive,
    );

    // Build the Interaction Shell
    // This part is rebuilt every time focus changes or active state changes.
    // Since FocusableActionDetector is a StatefulWidget internally, it preserves
    // the FocusNode as long as it stays in the tree, solving the focus loss issue.
    return FocusTraversalOrder(
      order: NumericFocusOrder(focusOrder),
      child: FocusableActionDetector(
        focusNode: _focusNode,
        actions: _actions,
        shortcuts: widget.isEditing ? shortcuts : {},
        enabled: interactive,
        // Reason: `enabled` alone leaves the shell focusable under
        // `NavigationMode.directional` (D-pad UIs): an invisible extra stop
        // in front of the tile's own content. The tile content is unaffected.
        skipTraversal: !interactive,
        onFocusChange: (hasFocus) {
          // If we lose focus while item was active (eg. moving),
          // cancel interaction to clean state (close Trash, put back item).
          if (!hasFocus && isActive) {
            controller.cancelInteraction();
            _announce(guidance.a11yCancel);
          }
        },
        onShowFocusHighlight: (focused) {
          if (_isFocused != focused) {
            setState(() => _isFocused = focused);
          }
        },
        child: Listener(
          onPointerDown: _handlePointerDownFocus,
          child: Semantics(
            container: true,
            label: semanticLabel,
            hint: widget.isEditing
                ? (isActive ? guidance.semanticsHintDrop : guidance.semanticsHintGrab)
                : null,
            selected: isSelected,
            // Cursor floor for the tile.
            //
            // Every MouseRegion between here and the pointer defers:
            // `FocusableActionDetector` builds one with no cursor, and so does
            // `GuidanceInteractor`. Flutter resolves the cursor from the
            // innermost NON-deferring region on the hit path, so without this
            // annotation the search walks straight past the tile and lands on
            // the rubberband region that `DashboardOverlay` installs as an
            // ancestor — every tile would show the lasso's `precise` cursor.
            //
            // `basic` is exactly what the tile resolved to before this existed
            // (nothing set a cursor, so the framework fell back to it), and
            // anything deeper — resize handles, application content — still
            // wins by being closer to the pointer. It is a floor, not an
            // override.
            child: MouseRegion(
              cursor: SystemMouseCursors.basic,
              child: Opacity(
                // Hide if dragged or fluid-resized AND not the feedback
                opacity: ((isActive && !widget.isFeedback) || isResizeGhost) ? 0.0 : 1.0,
                // The two chrome layers are UNCONDITIONAL, and that is the
                // whole point: `Container(decoration: null)` emits neither a
                // DecoratedBox nor the border's padding, so every selection,
                // focus, displaced or nest-hover transition used to RE-PARENT
                // the cached content — destroying the application subtree
                // inside the tile and, with it, a NestedDashboard's overlay
                // in the middle of the gesture that overlay was driving.
                // `const BoxDecoration()` paints nothing and zero padding
                // lays out identically, so the shape is fixed at the cost of
                // two no-op render objects. Keep any new chrome layer here
                // unconditional too.
                //
                // The wrapper sits ABOVE the decoration so its handles,
                // its resolver call and the guidance hover measure the OUTER
                // tile, the box the overlay's press hit-tests. Below it, a
                // focus border shrank that box by 6-8 px on selection.
                child: DashboardItemWrapper(
                  item: widget.item,
                  child: DecoratedBox(
                    decoration: decoration ?? const BoxDecoration(),
                    child: Padding(
                      // What Container derives from `decoration.padding`: a
                      // border insets the content by its own width.
                      padding: decoration?.padding ?? EdgeInsets.zero,
                      child: _cachedWidget, // Use the cached heavy content
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  BoxDecoration? _resolveDecoration({
    required DashboardItemStyle style,
    required bool isNestHovered,
    required bool isDisplaced,
    required bool isEditing,
    required bool isFocused,
    required bool isSelected,
    required bool isActive,
  }) {
    if (isNestHovered) {
      return style.nestTargetDecoration ??
          BoxDecoration(
            border: Border.all(
              color: style.nestTargetColor ?? style.activeColor ?? DefaultColors.active,
              width: 4,
            ),
            borderRadius: style.borderRadius,
          );
    }

    if (isDisplaced && (style.displacedDecoration != null || style.displacedColor != null)) {
      return style.displacedDecoration ??
          BoxDecoration(
            border: Border.all(
              color: style.displacedColor!,
              width: 3,
            ),
            borderRadius: style.borderRadius,
          );
    }

    if (isEditing && (isFocused || isSelected)) {
      return style.focusDecoration ??
          BoxDecoration(
            border: Border.all(
              color: isActive
                  ? (style.activeColor ?? DefaultColors.active)
                  : (style.focusColor ?? DefaultColors.focus),
              width: (isActive || isFocused) ? 4 : 3,
            ),
            borderRadius: style.borderRadius,
          );
    }

    return null;
  }
}

/// A highly optimized performance widget that shields its child subtree from rebuilds
/// during continuous desktop window resizing.
///
/// It only invalidates the cached widget when the resolved layout type of type [T]
/// (defined by the developer) changes or when the item's content signature updates.
class DashboardBreakpointBuilder<T> extends StatefulWidget {
  /// Creates a [DashboardBreakpointBuilder].
  const DashboardBreakpointBuilder({
    required this.width,
    required this.height,
    required this.item,
    required this.resolver,
    required this.builder,
    super.key,
  });

  /// The live width of the layout item in pixels.
  final double width;

  /// The live height of the layout item in pixels.
  final double height;

  /// The layout item metadata.
  final LayoutItem item;

  /// A pure function mapping current pixel dimensions to a developer-defined layout state of type [T].
  final T Function(double width, double height) resolver;

  /// Rebuilds only when the resolved layout type [T] changes.
  final Widget Function(
    BuildContext context,
    LayoutItem item,
    T layout,
    double width,
    double height,
  ) builder;

  @override
  State<DashboardBreakpointBuilder<T>> createState() => _DashboardBreakpointBuilderState<T>();
}

class _DashboardBreakpointBuilderState<T> extends State<DashboardBreakpointBuilder<T>> {
  Widget? _cachedChild;
  late T _currentLayout;
  late int _lastItemSignature;

  @override
  void initState() {
    super.initState();
    _currentLayout = widget.resolver(widget.width, widget.height);
    _lastItemSignature = widget.item.contentSignature;
  }

  @override
  void didUpdateWidget(covariant DashboardBreakpointBuilder<T> oldWidget) {
    super.didUpdateWidget(oldWidget);

    // Evaluate the resolver using the new dimensions
    final newLayout = widget.resolver(widget.width, widget.height);
    final signatureChanged = widget.item.contentSignature != _lastItemSignature;

    // Reason: Only invalidate the cached subtree if a real breakpoint was crossed
    // or if the underlying item content signature has been mutated.
    if (_currentLayout != newLayout || signatureChanged) {
      _currentLayout = newLayout;
      _lastItemSignature = widget.item.contentSignature;
      _cachedChild = null; // Forces a rebuild in the next pass
    }
  }

  @override
  Widget build(BuildContext context) {
    _cachedChild ??= widget.builder(
      context,
      widget.item,
      _currentLayout,
      widget.width,
      widget.height,
    );
    return _cachedChild!;
  }
}
