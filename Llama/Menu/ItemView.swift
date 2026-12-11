import AppKit

/// Minimal base class for interactive menu items.
/// Provides a shared background container with selection highlight and a content area for subclasses.
///
/// Highlighting is driven by the menu's own highlight state (see
/// `MenuController.menu(_:willHighlight:)`), which keeps at most one item lit.
class ItemView: NSView {
  let backgroundView = NSView()
  let contentView = NSView()

  private(set) var isHighlighted = false

  // MARK: - Customization hooks

  /// Override to disable selection highlight based on dynamic state (e.g., only when server is running).
  var highlightEnabled: Bool { true }
  /// Called whenever the selection highlight changes.
  func highlightDidChange(_ highlighted: Bool) {}
  /// Override to refresh live content in place without rebuilding the menu.
  func refresh() {}

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    translatesAutoresizingMaskIntoConstraints = false
    setupContainers()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func setupContainers() {
    wantsLayer = true
    backgroundView.wantsLayer = true

    addSubview(backgroundView)
    backgroundView.addSubview(contentView)

    backgroundView.pinToSuperview(
      leading: Layout.outerHorizontalPadding,
      trailing: Layout.outerHorizontalPadding
    )
    contentView.pinToSuperview(
      top: Layout.verticalPadding,
      leading: Layout.innerHorizontalPadding,
      trailing: Layout.innerHorizontalPadding,
      bottom: Layout.verticalPadding
    )

    // Pin every menu row to the current menu width so subclasses don't repeat it
    // and long labels truncate instead of widening the menu.
    widthAnchor.constraint(equalToConstant: Layout.menuWidth).isActive = true
  }

  // MARK: - Highlight handling

  /// Programmatically set selection highlight.
  func setHighlight(_ highlighted: Bool) {
    let shouldHighlight = highlighted && highlightEnabled
    guard shouldHighlight != isHighlighted else { return }
    isHighlighted = shouldHighlight
    backgroundView.setHighlight(shouldHighlight, cornerRadius: Layout.cornerRadius)
    highlightDidChange(shouldHighlight)
  }

  /// Whether the mouse pointer is over this row right now -- read from the
  /// current pointer position rather than tracking areas, so it stays right
  /// even when AppKit drops an enter/exit event.
  var containsPointer: Bool {
    guard let window else { return false }
    let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
    return bounds.contains(point)
  }

  // MARK: - Helpers

  /// Opens a URL in the default browser and closes the menu. Use this for any
  /// link handler rather than calling `NSWorkspace` directly: the menu won't
  /// close on its own (see `dismissMenu`), and pairing the two here keeps a new
  /// link from silently forgetting to dismiss.
  func openInBrowser(_ url: URL) {
    // Async on purpose. The synchronous `open(_:)` sends LaunchServices a
    // sync XPC message and sleeps until it replies, which doesn't happen until
    // the handler app is up -- a cold browser start blocks the main thread long
    // enough to be reported as an app hang. Nothing here needs the result, so
    // there's no reason to wait for it.
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
    dismissMenu()
  }

  /// Opens a WebUI link in the Safari Web App installed for the server when
  /// there is one (see `SafariWebApp`), otherwise in the default browser, and
  /// closes the menu.
  func openChat(_ url: URL) {
    SafariWebApp.open(url)
    dismissMenu()
  }

  /// Dismisses the enclosing menu. Our menu items are disabled so clicks don't
  /// auto-close the menu (see the class note), which means a handler that
  /// navigates away has to close the menu itself. Without this the menu lingers;
  /// it only appeared to close before by luck, when launching the browser
  /// happened to deactivate the app.
  ///
  /// Closes without the fade animation -- the link handlers all switch to
  /// another app (the browser), so an instant close reads cleaner than watching
  /// the menu fade out while that app comes forward.
  func dismissMenu() {
    enclosingMenuItem?.menu?.cancelTrackingWithoutAnimation()
  }

  /// Helper to add a click gesture recognizer to a view (defaults to self).
  @discardableResult
  func addGesture(
    to view: NSView? = nil,
    action: Selector
  ) -> NSClickGestureRecognizer {
    let targetView = view ?? self
    let click = NSClickGestureRecognizer(target: self, action: action)
    targetView.addGestureRecognizer(click)
    return click
  }
}
