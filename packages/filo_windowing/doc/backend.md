# Backend contract

`FiloWindowingBackend` is the synchronous boundary between Flutter's windowing
controllers and the Filo embedder. The package never talks to Wayland, Vulkan,
or FFI directly.

## Synchronous creation

```dart
FiloWindowHandle createWindow(FiloWindowRequest request);
```

This method is called from the UI isolate. It must create the native window and
its Flutter view before returning.

The returned `viewId` must already be present in `PlatformDispatcher.views`:

```dart
final view = WidgetsBinding.instance.platformDispatcher.views
    .firstWhere((view) => view.viewId == handle.viewId);
```

If it is not, the controller factory throws a `StateError`. The package does not
use a placeholder view; a controller must have a real root view immediately.

The backend may return the implicit view (`viewId == 0`) from the first create
request when `request.preferredViewId == 0`. If it cannot adopt that view, it
may create a new view and return another id.

## Request fields

| Field             | Meaning                                                                |
| ----------------- | ---------------------------------------------------------------------- |
| `kind`            | `toplevel`, `popup`, or `layer`                                        |
| `size`            | Preferred logical content size; null means size to content             |
| `constraints`     | Logical min/max size constraints                                       |
| `resizable`       | Whether the user may resize after creation                             |
| `sizedToContent`  | Whether the backend derives the window size from its content           |
| `modal`           | Whether a dialog is modal to `parentViewId`                            |
| `decorated`       | Whether the window has decorations                                     |
| `grab`            | Request an explicit `xdg_popup.grab`; tooltips should leave this false |
| `title`           | Initial title                                                          |
| `parentViewId`    | Parent window view id, or -1                                           |
| `preferredViewId` | Suggested view id to adopt (usually 0), or -1                          |
| `positioner`      | Popup/tooltip placement, including its anchor rect                     |
| `layer`           | Layer-shell properties, required for `layer` windows                   |

All `Size`, `Rect`, and `Offset` values are **logical pixels**. Convert to
physical or native coordinates in the backend using the view's device pixel
ratio.

## Handle fields

`FiloWindowHandle` carries the initial state so the controller can be fully
initialized before any callback is delivered:

- `viewId`
- `contentSize`
- `title`
- `toplevelState` (the `xdg_toplevel.state` bitmask)
- `wmCapabilities` (the `xdg_toplevel.wm_capabilities` bitmask)
- `offsetFromParent` (popups)

Do not invoke observer callbacks for a new window during `createWindow`; return
the initial state in the handle instead. Callbacks may be invoked once
`observe` has returned.

## Size to content

When `size` is null, `sizedToContent` is true and the backend owns the window
size until the content asks for a different one. It must:

- create the native window at a valid placeholder size: the minimum constraint,
  or 1×1 when unconstrained;
- report loose view constraints (`has_constraints` with the constraint bounds in
  physical pixels) so the framework can choose the content size;
- treat the extent of the presented frame as the content size. The frame extent
  is the `FlutterBackingStoreConfig.size` passed to the backing-store callback,
  or `FlutterLayer.size` / the backing-store extent in the present callback.
  Convert it from physical to logical pixels before resizing the native
  surface;
- keep tracking and keep reporting loose constraints for a non-resizable
  window, so a later content change resizes the window again;
- for a resizable window, stop after the initial content-driven resize and send
  tight constraints at that size. Later user resizes are reported as normal
  configures;
- for a layer surface, content-size only the axes that are not anchored to both
  opposite edges. An anchored axis is owned by the compositor and stays tight
  at the configured size;
- when constraints change, update both the native minimum/maximum and the
  bounds used for loose metrics, then request a relayout;
- when `setSize` is called, leave size-to-content mode and apply the requested
  size.

A zero layer-surface dimension means the compositor owns that axis; it is not
the same as content sizing.

The backend learns the content size only from rendered frames. It must not use
`FlutterView.physicalSize` or the last metrics width/height: those are the
window size last reported to the engine, not the size the framework chose.

## Observing a window

```dart
void observe(int viewId, FiloWindowObserver observer);
```

`observe` registers the callbacks for a window returned by `createWindow`. The
controller calls it immediately after construction, before the current UI task
returns.

The callbacks are invoked **synchronously on the UI isolate**, on the thread
that owns the windowing loop. `FiloWindowObserver` carries the values:

| Callback                     | Meaning                                              |
| ---------------------------- | ---------------------------------------------------- |
| `onConfigure(Size)`          | The compositor configured a new logical content size |
| `onStateChanged(int)`        | The `xdg_toplevel.state` bitmask changed             |
| `onCapabilitiesChanged(int)` | The `xdg_toplevel.wm_capabilities` bitmask changed   |
| `onTitleChanged(String)`     | The title changed                                    |
| `onMoved(Offset)`            | A popup moved, relative to its parent                |
| `onClose()`                  | A close was requested; the window is still alive     |
| `onDestroy()`                | The native window and its Flutter view are gone      |

`onDestroy` is the last callback for a window; after it returns the backend may
release the native callables.

Creating a window from inside a callback calls back into the engine
synchronously. Defer it with `scheduleMicrotask` or a post-frame callback.
`destroyWindow`, `setTitle`, `setSize`, and `notifyListeners` are safe.

## Synchronous operations

The remaining methods are also synchronous:

- `destroyWindow`
- `setTitle`
- `setSize`
- `setConstraints`
- `activate`
- `setMaximized`
- `setMinimized`
- `setFullscreen`
- `updatePosition`
- `updateLayerSurface`
- `setBackgroundEffect`
- `removeBackgroundEffect`
- `isBackgroundEffectAvailable`
- `setParent`

They may enqueue native work, but they must not return a controller or a view id
that is not yet usable. For state that the compositor controls (maximized,
minimized, fullscreen, actual content size), report the real state through the
observer.

`destroyWindow` must be idempotent.

## Close and destroy

### `onClose`

The user or compositor asked the window to close. The package forwards this to
the controller's delegate. The backend must keep the window alive until Dart
calls `destroyWindow`.

The default delegates destroy immediately; an application can override them to
save state or cancel the close.

### `onDestroy`

The native window and its Flutter view are gone. Invoke this for:

- destruction requested through `destroyWindow`
- external destruction
- parent-child cascade destruction

The controller marks itself destroyed and calls its delegate's
`onWindowDestroyed` exactly once.

## Layer windows

A `layer` request creates a `zwlr_layer_shell_v1` surface. `request.layer`
carries:

| Field                   | Meaning                                            |
| ----------------------- | -------------------------------------------------- |
| `layer`                 | `background`, `bottom`, `top`, or `overlay`        |
| `anchors`               | An edge bitmask (`top`, `bottom`, `left`, `right`) |
| `exclusiveZone`         | Reserved space; -1 ignores other zones             |
| `keyboardInteractivity` | `none`, `exclusive`, or `onDemand`                 |
| `margin`                | Distance from the anchored edges                   |
| `output`                | output id, 0 to denote no output preference        |
| `namespace`             | Non-empty role namespace, e.g. `my-bar`            |
| `acceptsInput`          | Whether the surface receives pointer/touch input   |

The backend must reject a zero width or height that is not anchored to both
opposite edges. The output and namespace are fixed at creation;
`updateLayerSurface` applies the remaining double-buffered properties. A
compositor without wlr-layer-shell reports the create as unsupported (status 3).

Output ids are stable for the compositor session: the same connector keeps the
same id after an unplug/replug. The backend reports the current outputs through
`outputs`; an id that is not currently connected is rejected at create time.

Layer surfaces may be transparent; the Filo embedder presents them with
premultiplied alpha when the compositor supports it.

## Background effects

```dart
void setBackgroundEffect(int viewId, Rect region, FiloBackgroundEffect effect);
void removeBackgroundEffect(int viewId);
```

These map to the Wayland `ext-background-effect-v1` protocol. `region` is in
surface-local logical pixels and is clipped by the compositor to the surface;
`null`/removal is expressed by calling `removeBackgroundEffect`. The currently
defined effect is `FiloBackgroundEffect.blur`.

`isBackgroundEffectAvailable` reports whether the compositor advertised the
manager and the blur capability in its latest capabilities event. It is a
snapshot: it can be false before the first event arrives or after the capability
is withdrawn.

The request is double-buffered on the `wl_surface` and takes effect on the next
commit. A compositor without `ext_background_effect_manager_v1` (or without the
blur capability) reports the operation as unsupported (status 3). Removing an
effect on a surface that never had one succeeds.

All Filo surfaces are presented with premultiplied alpha when the compositor
supports it, so the blur is visible through translucent Flutter content.

## Parent and child windows

The backend owns the native parent relationship:

- dialogs receive `parentViewId`
- tooltips and popups receive `parentViewId`
- satellites receive `parentViewId` and may later receive `setParent`

When a parent is destroyed, the backend must destroy its dependent children and
invoke `onDestroy` for each of them. The package does not duplicate that cascade
in Dart.

## Threading

All backend methods and observer callbacks run on the UI isolate. If the native
bridge receives callbacks on another thread, marshal them to the UI isolate
before invoking the observer.

## Error handling

Throw `FiloWindowingException` (or another exception) when a create operation
cannot complete. Controller factories propagate the exception to the caller.

If the backend creates a window but the package cannot resolve its view or
finish constructing the controller, the package calls `destroyWindow` for that
view before rethrowing.
