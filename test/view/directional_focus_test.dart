import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sliver_dashboard/sliver_dashboard.dart';
import 'package:sliver_dashboard/src/view/dashboard_item_widget.dart';

/// Tile content, optionally one focus stop of its own (what a D-pad app draws).
/// Records its `FocusNode` per id and counts mounts (to catch re-parenting).
class _Content extends StatefulWidget {
  const _Content(this.id, {required this.focusable});

  final String id;
  final bool focusable;

  static final Map<String, FocusNode> nodes = {};
  static int mounts = 0;

  @override
  State<_Content> createState() => _ContentState();
}

class _ContentState extends State<_Content> {
  late final FocusNode _node = FocusNode(debugLabel: 'content(${widget.id})');

  @override
  void initState() {
    super.initState();
    _Content.mounts++;
    _Content.nodes[widget.id] = _node;
  }

  @override
  void dispose() {
    if (identical(_Content.nodes[widget.id], _node)) _Content.nodes.remove(widget.id);
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final box = ColoredBox(color: Colors.blue, child: Text(widget.id));
    return widget.focusable ? Focus(focusNode: _node, child: box) : box;
  }
}

/// The interaction shell's node of tile [id] (debug label set by the package).
FocusNode _shell(String id) => FocusManager.instance.rootScope.descendants
    .firstWhere((n) => n.debugLabel == 'DashboardItem($id)');

bool _isShell(FocusNode? n) => n?.debugLabel?.startsWith('DashboardItem(') ?? false;

void main() {
  late DashboardController controller;

  setUp(() {
    _Content.nodes.clear();
    _Content.mounts = 0;
    controller = DashboardController(
      initialSlotCount: 4,
      initialLayout: const [
        LayoutItem(id: 'A', x: 0, y: 0, w: 1, h: 1),
        LayoutItem(id: 'B', x: 1, y: 0, w: 1, h: 1),
        LayoutItem(id: 'C', x: 2, y: 0, w: 1, h: 1),
        LayoutItem(id: 'S', x: 0, y: 1, w: 3, h: 1, isStatic: true),
      ],
    );
  });

  tearDown(() => controller.dispose());

  Widget harness({
    required NavigationMode mode,
    bool focusableContent = true,
    VoidCallback? onEscape,
    VoidCallback? onUndo,
    VoidCallback? onRedo,
  }) {
    return MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(navigationMode: mode),
          child: Scaffold(
            body: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () => onEscape?.call(),
                const SingleActivator(LogicalKeyboardKey.keyZ, control: true): () => onUndo?.call(),
                const SingleActivator(LogicalKeyboardKey.keyY, control: true): () => onRedo?.call(),
              },
              child: Dashboard<String>(
                controller: controller,
                itemBuilder: (context, item) => _Content(item.id, focusable: focusableContent),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> sendCtrl(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      await tester.sendKeyEvent(key);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
    await tester.pumpAndSettle();
  }

  group('View mode: the shell is never a focus stop', () {
    for (final mode in NavigationMode.values) {
      testWidgets("arrows move between the tiles' own content ($mode)", (tester) async {
        await tester.pumpWidget(harness(mode: mode));
        await tester.pumpAndSettle();

        for (final id in ['A', 'B', 'C', 'S']) {
          expect(_shell(id).skipTraversal, isTrue, reason: id);
        }

        _Content.nodes['A']!.requestFocus();
        await tester.pump();
        final mountsBefore = _Content.mounts;

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, same(_Content.nodes['B']));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, same(_Content.nodes['C']));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, same(_Content.nodes['B']));

        expect(_Content.mounts, mountsBefore, reason: 'traversal must not remount content');
      });

      testWidgets('a press does not focus the shell ($mode)', (tester) async {
        await tester.pumpWidget(harness(mode: mode, focusableContent: false));
        await tester.pumpAndSettle();

        await tester.tap(find.text('A'));
        await tester.pumpAndSettle();

        expect(_isShell(FocusManager.instance.primaryFocus), isFalse);
      });
    }

    testWidgets('traditional mode keeps the shell unfocusable', (tester) async {
      await tester.pumpWidget(harness(mode: NavigationMode.traditional));
      await tester.pumpAndSettle();

      expect(_shell('A').canRequestFocus, isFalse);
    });
  });

  group('Edit mode', () {
    setUp(() => controller.setEditMode(true));

    testWidgets('directional: the shell is a focus stop and is decorated', (tester) async {
      await tester.pumpWidget(
        harness(mode: NavigationMode.directional, focusableContent: false),
      );
      await tester.pumpAndSettle();

      for (final id in ['A', 'B', 'C']) {
        expect(_shell(id).skipTraversal, isFalse, reason: id);
        expect(_shell(id).canRequestFocus, isTrue, reason: id);
      }

      _shell('A').requestFocus();
      await tester.pump();
      final mountsBefore = _Content.mounts;

      // Nothing grabbed: the arrow is not the grid's, it moves the focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, same(_shell('B')));
      expect(controller.layout.value.firstWhere((i) => i.id == 'B').x, 1);

      final chrome = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.ancestor(of: find.text('B'), matching: find.byType(DashboardItem)),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(
        (chrome.decoration as BoxDecoration).border!.top.color,
        DashboardItemStyle.defaultStyle.focusColor,
      );
      expect(_Content.mounts, mountsBefore, reason: 'focus chrome must not remount content');
    });

    for (final mode in NavigationMode.values) {
      testWidgets("a static tile's shell is never a stop nor focused by a press ($mode)",
          (tester) async {
        await tester.pumpWidget(harness(mode: mode, focusableContent: false));
        await tester.pumpAndSettle();

        expect(_shell('S').skipTraversal, isTrue);

        await tester.tap(find.text('S'));
        await tester.pumpAndSettle();

        expect(_shell('S').hasPrimaryFocus, isFalse);
      });

      testWidgets('leaving edit mode hands the focus to the tile content ($mode)', (tester) async {
        await tester.pumpWidget(harness(mode: mode));
        await tester.pumpAndSettle();

        _shell('A').requestFocus();
        await tester.pump();
        expect(_shell('A').hasPrimaryFocus, isTrue);

        controller.setEditMode(false);
        await tester.pumpAndSettle();

        expect(FocusManager.instance.primaryFocus, same(_Content.nodes['A']));
      });

      testWidgets('leaving edit mode drops the focus from a tile with no stop ($mode)',
          (tester) async {
        await tester.pumpWidget(harness(mode: mode, focusableContent: false));
        await tester.pumpAndSettle();

        _shell('A').requestFocus();
        await tester.pump();

        controller.setEditMode(false);
        await tester.pumpAndSettle();

        final focused = FocusManager.instance.primaryFocus;
        expect(_isShell(focused), isFalse);
        expect(focused?.canRequestFocus ?? true, isTrue);
      });
    }

    testWidgets('re-entering edit mode in the same frame keeps the focus', (tester) async {
      await tester.pumpWidget(harness(mode: NavigationMode.directional));
      await tester.pumpAndSettle();

      _shell('A').requestFocus();
      await tester.pump();

      controller.setEditMode(false);
      await tester.pump(); // didUpdateWidget schedules the hand-off.
      controller.setEditMode(true);
      await tester.pumpAndSettle();

      expect(_shell('A').hasPrimaryFocus, isTrue);
    });
  });

  group('Keys with nothing to do fall through', () {
    setUp(() => controller.setEditMode(true));

    testWidgets('Escape reaches the ancestors only when nothing is selected', (tester) async {
      var escapes = 0;
      await tester.pumpWidget(
        harness(
          mode: NavigationMode.traditional,
          focusableContent: false,
          onEscape: () => escapes++,
        ),
      );
      await tester.pumpAndSettle();
      _shell('A').requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(escapes, 1);

      controller.selectedItemIds.value = {'B'};
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller.selectedItemIds.value, isEmpty);
      expect(escapes, 1, reason: 'clearing the selection consumes the key');
    });

    testWidgets('Undo / Redo reach the ancestors only with an empty history', (tester) async {
      var undos = 0;
      var redos = 0;
      await tester.pumpWidget(
        harness(
          mode: NavigationMode.traditional,
          focusableContent: false,
          onUndo: () => undos++,
          onRedo: () => redos++,
        ),
      );
      await tester.pumpAndSettle();
      _shell('A').requestFocus();
      await tester.pump();
      expect(controller.canUndo.value, isFalse);
      expect(controller.canRedo.value, isFalse);

      await sendCtrl(tester, LogicalKeyboardKey.keyZ);
      await sendCtrl(tester, LogicalKeyboardKey.keyY);
      expect((undos, redos), (1, 1));

      controller.addItem(const LayoutItem(id: 'D', x: 3, y: 0, w: 1, h: 1));
      await tester.pumpAndSettle();

      await sendCtrl(tester, LogicalKeyboardKey.keyZ);
      expect(controller.layout.value.any((i) => i.id == 'D'), isFalse);
      await sendCtrl(tester, LogicalKeyboardKey.keyY);
      expect(controller.layout.value.any((i) => i.id == 'D'), isTrue);
      expect((undos, redos), (1, 1), reason: 'a real undo / redo consumes the key');
    });
  });

  group('Remote and game pad keys grab and drop', () {
    setUp(() => controller.setEditMode(true));

    for (final key in [LogicalKeyboardKey.select, LogicalKeyboardKey.gameButtonA]) {
      testWidgets(key.keyLabel, (tester) async {
        await tester.pumpWidget(
          harness(mode: NavigationMode.directional, focusableContent: false),
        );
        await tester.pumpAndSettle();
        _shell('A').requestFocus();
        await tester.pump();

        await tester.sendKeyEvent(key);
        await tester.pump();
        expect(controller.isDragging.value, isTrue);
        expect(controller.activeItemId.value, 'A');

        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
        expect(controller.isDragging.value, isFalse);
      });
    }
  });
}
