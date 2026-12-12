// ignore_for_file: implementation_imports, invalid_use_of_internal_member

import 'dart:ui' show FlutterView, Offset, Rect, Size;

import 'package:filo_windowing/filo_windowing.dart';
import 'package:flutter/src/widgets/_window.dart';
import 'package:flutter/src/widgets/_window_positioner.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBackend backend;
  late FlutterView view;
  late FiloWindowingOwner owner;

  setUp(() {
    backend = FakeBackend();
    view = WidgetsBinding.instance.platformDispatcher.views.first;
    owner = installFiloWindowing(backend: backend, viewResolver: (_) => view);
  });

  test(
    'a regular window adopts the implicit view and forwards its request',
    () {
      final delegate = _RegularDelegate();
      final controller = owner.createRegularWindowController(
        delegate: delegate,
        size: const Size(800, 600),
        constraints: const BoxConstraints(minWidth: 320, minHeight: 240),
        title: 'hello',
        resizable: true,
      );

      expect(controller.rootView, same(view));
      expect(backend.lastViewId, 0);
      expect(backend.observers.keys, contains(0));

      final request = backend.requests.single;
      expect(request.kind, FiloWindowKind.toplevel);
      expect(request.size, const Size(800, 600));
      expect(
        request.constraints,
        const BoxConstraints(minWidth: 320, minHeight: 240),
      );
      expect(request.title, 'hello');
      expect(request.preferredViewId, 0);
      expect(request.parentViewId, -1);
    },
  );

  test('sizedToContent controllers request content sizing', () {
    final regular = RegularWindowController.sizedToContent(
      delegate: _RegularDelegate(),
      constraints: const BoxConstraints(minWidth: 120, minHeight: 80),
      resizable: false,
      title: 'sized',
    );

    final regularRequest = backend.requests.last;
    expect(regularRequest.kind, FiloWindowKind.toplevel);
    expect(regularRequest.size, isNull);
    expect(
      regularRequest.constraints,
      const BoxConstraints(minWidth: 120, minHeight: 80),
    );
    expect(regularRequest.sizedToContent, isTrue);
    expect(regularRequest.resizable, isFalse);
    expect(regularRequest.title, 'sized');
    expect(regular.rootView, same(view));

    final dialog = DialogWindowController.sizedToContent(
      delegate: _DialogDelegate(),
      resizable: true,
      title: 'sized dialog',
    );

    final dialogRequest = backend.requests.last;
    expect(dialogRequest.kind, FiloWindowKind.toplevel);
    expect(dialogRequest.size, isNull);
    expect(dialogRequest.sizedToContent, isTrue);
    expect(dialogRequest.resizable, isTrue);
    expect(dialogRequest.title, 'sized dialog');
    expect(dialogRequest.parentViewId, -1);
    expect(dialog.rootView, same(view));
  });

  test('a sizedToContent window can still request an explicit size', () {
    final controller = RegularWindowController.sizedToContent(
      delegate: _RegularDelegate(),
    );
    final id = backend.lastViewId!;

    controller.setSize(const Size(320, 200));
    controller.setConstraints(
      const BoxConstraints(minWidth: 100, minHeight: 80),
    );

    expect(backend.calls, contains('setSize:$id:320.0x200.0'));
    expect(backend.calls, contains('setConstraints:$id'));
  });

  test('a layer window with no size is content-sized by default', () {
    owner.createLayerWindowController(
      delegate: _RegularDelegate(),
      layerSurface: const FiloLayerSurface(),
    );

    final request = backend.requests.single;
    expect(request.kind, FiloWindowKind.layer);
    expect(request.size, isNull);
    expect(request.sizedToContent, isTrue);
  });

  test('close requests call the delegate directly', () {
    final delegate = _RegularDelegate();
    owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;

    backend.observerFor(id).onClose?.call();

    expect(delegate.closeRequests, 1);
  });

  test('onDestroy calls the delegate and marks the controller destroyed', () {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    controller.addListener(() => notified++);

    backend.observerFor(id).onDestroy?.call();

    expect(delegate.destroyed, 1);
    expect(notified, 0);
    expect(controller.contentSize, Size.zero);
  });

  test('destroy asks the backend and reports the async destruction', () async {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;

    controller.destroy();
    expect(backend.calls, contains('destroy:$id'));

    await pumpEventQueue();
    expect(delegate.destroyed, 1);
  });

  test('onStateChanged updates the state and notifies listeners', () {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    controller.addListener(() => notified++);

    backend
        .observerFor(id)
        .onStateChanged
        ?.call(FiloToplevelState.activated.mask);

    expect(notified, 1);
    expect(controller.isActivated, isTrue);
  });

  test('onConfigure updates the content size and notifies listeners', () {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    controller.addListener(() => notified++);

    backend.observerFor(id).onConfigure?.call(const Size(640, 480));

    expect(notified, 1);
    expect(controller.contentSize, const Size(640, 480));
  });

  test('onMoved updates a popup offset and notifies listeners', () {
    final regular = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );
    final popup = owner.createPopupWindowController(
      delegate: _PopupDelegate(),
      constraints: const BoxConstraints(minWidth: 200, minHeight: 100),
      anchorRect: const Rect.fromLTWH(10, 20, 30, 40),
      positioner: const WindowPositioner(),
      parent: regular,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    popup.addListener(() => notified++);

    backend.observerFor(id).onMoved?.call(const Offset(12, -8));

    expect(notified, 1);
    expect(popup.offsetFromParent, const Offset(12, -8));
  });

  test('onTitleChanged updates the title and notifies listeners', () {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      title: 'before',
      resizable: true,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    controller.addListener(() => notified++);

    backend.observerFor(id).onTitleChanged?.call('native');

    expect(notified, 1);
    expect(controller.title, 'native');
  });

  test('setTitle updates the backend and the cached title', () {
    final delegate = _RegularDelegate();
    final controller = owner.createRegularWindowController(
      delegate: delegate,
      size: const Size(100, 100),
      title: 'before',
      resizable: true,
    );
    final id = backend.lastViewId!;
    var notified = 0;
    controller.addListener(() => notified++);

    controller.setTitle('after');

    expect(backend.calls, contains('setTitle:$id:after'));
    expect(controller.title, 'after');
    expect(notified, 1);
  });

  test('background effects go through the backend', () {
    final controller = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(200, 100),
      resizable: true,
    );
    final id = backend.lastViewId!;

    controller.setBackgroundEffect(
      FiloRect(x: 0, y: 0, width: 200, height: 100),
    );
    controller.setBackgroundEffect(
      FiloRect(x: 10, y: 20, width: 30, height: 40),
      FiloBackgroundEffect.blur,
    );
    controller.removeBackgroundEffect();

    expect(backend.calls, contains('setBackgroundEffect:$id:blur:200x100'));
    expect(backend.calls, contains('setBackgroundEffect:$id:blur:30x40'));
    expect(backend.calls, contains('removeBackgroundEffect:$id'));
  });

  test('factory-typed controllers expose background effects', () {
    final controller = RegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(120, 80),
    );
    final id = backend.lastViewId!;

    controller.setBackgroundEffect(FiloRect(x: 4, y: 8, width: 60, height: 40));
    controller.removeBackgroundEffect();

    expect(backend.calls, contains('setBackgroundEffect:$id:blur:60x40'));
    expect(backend.calls, contains('removeBackgroundEffect:$id'));
  });

  test('background effect availability reflects the backend', () {
    expect(owner.isBackgroundEffectAvailable, isTrue);

    backend.backgroundEffectAvailable = false;
    expect(owner.isBackgroundEffectAvailable, isFalse);

    final controller = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );
    expect(controller.isBackgroundEffectAvailable, isFalse);
  });

  test('outputs are exposed and can be found by id', () {
    backend.outputs = const <FiloOutput>[
      FiloOutput(id: 'DP-1', description: 'External display'),
      FiloOutput(id: 'eDP-1'),
    ];

    expect(owner.outputs, hasLength(2));
    expect(owner.outputs.first.name, 'DP-1');
    expect(owner.outputById('DP-1')?.description, 'External display');
    expect(owner.outputById('HDMI-A-1'), isNull);
  });

  test(
    'a layer window adopts the implicit view and carries its layer surface',
    () {
      final delegate = _RegularDelegate();
      final controller = owner.createLayerWindowController(
        delegate: delegate,
        layerSurface: FiloLayerSurface(
          layer: FiloLayer.overlay,
          anchors:
              FiloLayerAnchors.top |
              FiloLayerAnchors.left |
              FiloLayerAnchors.right,
          exclusiveZone: 32,
          keyboardInteractivity: FiloLayerKeyboardInteractivity.onDemand,
          margin: FiloInsets(top: 4, left: 8, right: 8),
          output: 'DP-1',
          namespace: 'filo-test',
          acceptsInput: false,
        ),
        size: const Size(0, 32),
      );

      expect(controller.rootView, same(view));
      expect(backend.lastViewId, 0);
      expect(controller.layerSurface.layer, FiloLayer.overlay);

      final request = backend.requests.single;
      expect(request.kind, FiloWindowKind.layer);
      expect(request.preferredViewId, 0);
      expect(request.resizable, isFalse);
      expect(request.sizedToContent, isFalse);

      final layer = request.layer!;
      expect(layer.anchors.value, 1 | 4 | 8);
      expect(layer.anchors.isTop, isTrue);
      expect(layer.anchors.isBottom, isFalse);
      expect(layer.exclusiveZone, 32);
      expect(
        layer.keyboardInteractivity,
        FiloLayerKeyboardInteractivity.onDemand,
      );
      expect(layer.margin.top, 4);
      expect(layer.margin.left, 8);
      expect(layer.output, 'DP-1');
      expect(layer.namespace, 'filo-test');
      expect(layer.acceptsInput, isFalse);
    },
  );

  test('a layer window can opt out of the implicit view', () {
    final optOutOwner = FiloWindowingOwner(
      backend: backend,
      viewResolver: (_) => view,
      reuseImplicitView: false,
    );

    optOutOwner.createLayerWindowController(
      delegate: _RegularDelegate(),
      layerSurface: const FiloLayerSurface(),
      size: const Size(100, 100),
    );

    expect(backend.requests.single.preferredViewId, -1);
    expect(backend.lastViewId, isNot(0));
  });

  test('updating layer properties goes through the backend', () {
    final controller = owner.createLayerWindowController(
      delegate: _RegularDelegate(),
      layerSurface: const FiloLayerSurface(),
    );

    controller.setAnchors(FiloLayerAnchors.bottom);
    controller.setExclusiveZone(-1);
    controller.setMargins(const FiloInsets.all(6));
    controller.setKeyboardInteractivity(
      FiloLayerKeyboardInteractivity.exclusive,
    );
    controller.setAcceptsInput(false);

    expect(controller.layerSurface.anchors.value, 2);
    expect(controller.layerSurface.exclusiveZone, -1);
    expect(controller.layerSurface.margin.bottom, 6);
    expect(
      controller.layerSurface.keyboardInteractivity,
      FiloLayerKeyboardInteractivity.exclusive,
    );
    expect(controller.layerSurface.acceptsInput, isFalse);

    expect(backend.layerSurfaceUpdates, hasLength(5));
    expect(backend.layerSurfaceUpdates[0].anchors?.value, 2);
    expect(backend.layerSurfaceUpdates[1].exclusiveZone, -1);
    expect(backend.layerSurfaceUpdates[2].margin?.bottom, 6);
    expect(
      backend.layerSurfaceUpdates[3].keyboardInteractivity,
      FiloLayerKeyboardInteractivity.exclusive,
    );
    expect(backend.layerSurfaceUpdates[3].acceptsInput, isNull);
    expect(backend.layerSurfaceUpdates[4].acceptsInput, isFalse);
    expect(backend.layerSurfaceUpdates[4].layer, isNull);

    controller.setLayer(FiloLayer.bottom);
    expect(controller.layerSurface.layer, FiloLayer.bottom);
    expect(backend.layerSurfaceUpdates, hasLength(6));
    expect(backend.layerSurfaceUpdates[5].layer, FiloLayer.bottom);
    expect(backend.layerSurfaceUpdates[5].acceptsInput, isNull);
  });

  test('a dialog is a parented toplevel', () {
    final regular = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );
    final regularId = backend.lastViewId!;

    final dialog = owner.createDialogWindowController(
      delegate: _DialogDelegate(),
      size: const Size(400, 300),
      parent: regular,
      title: 'dialog',
      resizable: true,
    );

    expect(dialog.parent, same(regular));
    expect(dialog.rootView, same(view));

    final request = backend.requests.last;
    expect(request.kind, FiloWindowKind.toplevel);
    expect(request.parentViewId, regularId);
    expect(request.modal, isTrue);
    expect(request.title, 'dialog');
  });

  test('a popup maps the positioner onto the backend request', () {
    final regular = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );
    final regularId = backend.lastViewId!;

    final popup = owner.createPopupWindowController(
      delegate: _PopupDelegate(),
      constraints: const BoxConstraints(minWidth: 200, minHeight: 100),
      anchorRect: const Rect.fromLTWH(10, 20, 30, 40),
      positioner: const WindowPositioner(
        parentAnchor: WindowPositionerAnchor.bottom,
        childAnchor: WindowPositionerAnchor.top,
        offset: Offset(1, 2),
        constraintAdjustment: WindowPositionerConstraintAdjustment(
          slideX: true,
          flipY: true,
        ),
      ),
      parent: regular,
    );

    expect(popup.parent, same(regular));

    final request = backend.requests.last;
    expect(request.kind, FiloWindowKind.popup);
    expect(request.parentViewId, regularId);
    expect(request.decorated, isFalse);
    expect(request.resizable, isFalse);
    expect(request.grab, isTrue);

    final positioner = request.positioner!;
    expect(positioner.size.width, 200);
    expect(positioner.size.height, 100);
    expect(positioner.anchorRect.x, 10);
    expect(positioner.anchorRect.y, 20);
    expect(positioner.anchorRect.width, 30);
    expect(positioner.anchorRect.height, 40);
    expect(positioner.anchor, FiloPositionerAnchor.bottom);
    expect(positioner.gravity, FiloPositionerGravity.top);
    expect(positioner.offset!.x, 1);
    expect(positioner.offset!.y, 2);
    expect(positioner.constrainsAdjustments!.value, 1 | 8);
  });

  test('a tooltip does not request a grab', () {
    final regular = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );

    owner.createTooltipWindowController(
      delegate: TooltipWindowControllerDelegate(),
      constraints: const BoxConstraints(minWidth: 40, minHeight: 20),
      anchorRect: const Rect.fromLTWH(4, 8, 10, 12),
      positioner: const WindowPositioner(),
      parent: regular,
    );

    final request = backend.requests.last;
    expect(request.kind, FiloWindowKind.popup);
    expect(request.grab, isFalse);
  });

  test('satellites are unsupported', () {
    final regular = owner.createRegularWindowController(
      delegate: _RegularDelegate(),
      size: const Size(100, 100),
      resizable: true,
    );

    expect(
      () => owner.createSatelliteWindowController(
        delegate: _SatelliteDelegate(),
        parent: regular,
        initialPositioner: const WindowPositioner(),
        resizable: true,
      ),
      throwsUnimplementedError,
    );
  });

  testWidgets('FiloLayerWindow renders the controller root view', (
    tester,
  ) async {
    final controller = owner.createLayerWindowController(
      delegate: _RegularDelegate(),
      layerSurface: const FiloLayerSurface(),
      size: const Size(200, 100),
    );

    await tester.pumpWidget(
      FiloLayerWindow(
        controller: controller,
        child: const Directionality(
          textDirection: TextDirection.ltr,
          child: Text('layer content'),
        ),
      ),
      wrapWithView: false,
    );

    expect(find.text('layer content'), findsOneWidget);
    expect(
      WindowScope.of(tester.element(find.text('layer content'))),
      same(controller),
    );
  });
}

class _RegularDelegate with RegularWindowControllerDelegate {
  int closeRequests = 0;
  int destroyed = 0;

  @override
  void onWindowCloseRequested(RegularWindowController controller) {
    closeRequests++;
  }

  @override
  void onWindowDestroyed() {
    destroyed++;
  }
}

class _DialogDelegate with DialogWindowControllerDelegate {
  @override
  void onWindowDestroyed() {}
}

class _PopupDelegate with PopupWindowControllerDelegate {
  @override
  void onWindowDestroyed() {}
}

class _SatelliteDelegate with SatelliteWindowControllerDelegate {
  @override
  void onWindowCloseRequested(SatelliteWindowController controller) {}

  @override
  void onWindowDestroyed() {}
}
