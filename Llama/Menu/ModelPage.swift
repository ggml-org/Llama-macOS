import AppKit

/// One model's page, which replaces the menu's list while it's open. A static
/// header establishes identity and exposes page-level actions; settings below
/// use the full width.
///
/// Rebuilt with the menu rather than updated in place, so it only describes
/// the rows for the model's current state. What's open and where back leads
/// stay with `MenuController`, which passes the navigation in as closures.
@MainActor
struct ModelPage {
  let model: Model
  /// Whether the title shows the id's leftover tags (see
  /// `ModelIdParser.collidingDisplayKeys`).
  let showTags: Bool
  let server: LlamaServer
  let modelManager: ModelManager
  let actionHandler: ModelActionHandler
  /// Returns to the model list.
  let onBack: () -> Void
  /// Rebuilds the menu in place, for actions that change the page's rows
  /// without a notification that would.
  let rebuildMenu: () -> Void
  /// Closes the menu and opens Settings on a tab.
  let openSettings: (SettingsTab) -> Void

  /// Where a non-chat model's page sends people to learn its API; nil for
  /// chat models, whose page leads with Chat instead.
  private static func howToUseUrl(for kind: ModelKind) -> URL? {
    switch kind {
    case .chat: nil
    case .decision: URL(string: "https://huggingface.co/blog/ggml-org/decision-models-in-llamacpp")
    case .embedding:
      URL(
        string:
          "https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md#post-v1embeddings-openai-compatible-embeddings-api"
      )
    }
  }

  /// Adds the page's rows to `menu`.
  func add(to menu: NSMenu) {
    let back = TextItemView(text: "Models", style: .back, onAction: onBack)
    // No separator below the back link: it and the identity header are both
    // page chrome, and a divider would cut navigation apart from the page it
    // belongs to. Whitespace does the grouping.
    menu.addItem(NSMenuItem.viewItem(with: back, minHeight: 28))

    let header = ModelPageHeaderView(
      model: model,
      server: server,
      showTags: showTags
    )
    menu.addItem(NSMenuItem.viewItem(with: header))
    // Right under the title, so it's the first thing seen after a Load that
    // went nowhere. The page rebuilds on status changes, so it appears as soon
    // as the server reports the failure and goes away on the next attempt.
    if server.didFailToLoad(model: model) {
      menu.addItem(NSMenuItem.viewItem(with: LoadFailureView()))
    }
    menu.addItem(NSMenuItem.viewItem(with: ExpandedModelDetailsView(model: model)))

    // Page actions as labeled menu rows -- bezel buttons read as dialog chrome
    // inside a menu and gray out whenever the app isn't frontmost. Chat leads
    // (the primary action on a model); Load/Unload follows the model's state
    // (status-change rebuilds keep it current); Delete closes the set.
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView(height: SeparatorView.pageHeight)))
    // Ahead of Chat when there's one: the row's "Update available" is what
    // sent the user here. The only tinted glyph on the page -- an accent
    // circle among the plain outline icons -- so it reads as news rather than
    // one more standing action, while keeping the page's one action-row
    // grammar. Outline, not filled: it matches the "Pause update" circle it
    // turns into, and a filled one was the heaviest mark on the page.
    // Detail is what it downloads -- only the changed files. Clicking starts it
    // and keeps the page open, where this row turns into the update's progress
    // (pause/resume); the model keeps working, and the rest of the page with
    // it, meanwhile.
    if modelManager.isUpdating(model) {
      menu.addItem(NSMenuItem.viewItem(with: UpdateProgressItemView(
        model: model, modelManager: modelManager, actionHandler: actionHandler)))
      // Every control for the update lives here, beside Pause: the updating
      // row in the list is plain navigation, like any installed row. No
      // confirm click -- it discards only the partial download; the model
      // stays installed, and "Update available" comes back.
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Cancel update", symbol: "xmark"
      ) { _ in
        actionHandler.cancelDownload(for: model)
        // Rebuild by hand, like starting one: the list's membership doesn't
        // change, so the downloads observer only refreshes.
        rebuildMenu()
      }))
    } else if let update = modelManager.updates[model.id] {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Update available", symbol: "arrow.down.circle",
        iconColor: .controlAccentColor, iconSize: 14,
        detail: Format.bytesAdaptive(update.downloadBytes)
      ) { _ in
        actionHandler.update(model: model)
        // Rebuild by hand: starting an update doesn't change which models the
        // list holds, so the downloads observer only refreshes, and this row
        // has to be swapped for the progress one.
        rebuildMenu()
      }))
    }
    // Decision and embedding models can't chat and the request builder only
    // writes chat requests, so both rows are left off their pages -- a Chat
    // row that opens a WebUI erroring on every message is worse than no row.
    // In Chat's place, the primary action is learning how to call one: the API
    // is the only way to use these, so the row links its docs -- the llama.cpp
    // blog post walks through a `/v1/systemone` request and response, and the
    // server README documents `/v1/embeddings`.
    if let howToUrl = Self.howToUseUrl(for: model.kind) {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "How to use", symbol: "book"
      ) { row in
        row.openInBrowser(howToUrl)
      }))
    } else {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Chat with model", symbol: "bubble.left"
      ) { row in
        // Opened through the row so the menu dismisses with the navigation.
        guard let url = LlamaServer.webuiUrl(modelId: model.id) else { return }
        row.openChat(url)
      }))
    }
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "Copy model ID", symbol: "doc.on.doc"
    ) { row in
      Clipboard.copy(model.id)
      row.flashConfirmation()
    }))
    // Braces rather than sliders: sliders read as "adjust settings", and with
    // a context-length picker right above, that invites reading this row as
    // model settings. Braces say code, and say it at the same visual weight
    // as the outline glyphs either side -- </> was tried and is three strokes
    // and much wider, so it pulls the eye to the middle of the menu. They are
    // also honest about what the page builds: a JSON body.
    // "API" earns its place: it's the word people scan for when they want to
    // use a model from their own code, and it was previously carried by the
    // word "curl" in the row this replaced. Without it the model page says
    // nothing about the API at all.
    // The API entry point for this model. It replaced a Copy curl command row
    // that sat here: the builder produces that same curl, and having both
    // implied they were for different things -- which taught exactly the wrong
    // lesson, since the builder exists to answer the questions the bare curl
    // left you with (how do I turn thinking off, add a schema, send an image).
    if model.kind == .chat {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Build an API request", symbol: "curlybraces"
      ) { row in
        // Opened through the row so the menu dismisses with the navigation --
        // same as Chat with model above.
        guard let url = RequestBuilder.stagePage(modelId: model.id) else { return }
        row.openInBrowser(url)
      }))
    }
    // The names this model answers to over the API, next to the row about
    // using it from code. Only when it has any: a row on every page inviting
    // you to add one would be clutter for everyone who never will. Clicking
    // opens the tab where they're edited. Shows what's in effect, so a
    // models.user.ini `alias` key wins here as it does in the server.
    let aliases = ModelAliases.overridden(for: model.id)
      ?? ModelAliases.names(for: model.id).joined(separator: ", ")
    if !aliases.isEmpty {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Aliases", symbol: "tag", detail: aliases
      ) { _ in
        openSettings(.aliases)
      }))
    }
    // The HF model card is where the id pays off -- license, description, the
    // org's other quants. Every managed model is HF-backed, so the id maps
    // straight to a repo URL.
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "View on Hugging Face", symbol: "arrow.up.right"
    ) { row in
      guard let url = URL(string: "https://huggingface.co/\(model.idBase)") else { return }
      row.openInBrowser(url)
    }))
    // Pin keeps a model at the top of the installed list. Like
    // Load/Unload, one row whose title says what clicking it will do. The page
    // rebuilds in place, so the row flips right away and the menu stays open.
    let isPinned = UserSettings.isPinned(model.id)
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: isPinned ? "Unpin" : "Pin",
      symbol: isPinned ? "pin.slash" : "pin"
    ) { _ in
      UserSettings.setPinned(model.id, !isPinned)
      rebuildMenu()
    }))
    // Load and Unload share one slot, so the row always says what clicking it
    // will do. Requests already load a model on demand, so Load isn't needed
    // for anything to work -- it's there because "load the model" is what
    // people reach for on a model page, and to warm a big model up before
    // the first request rather than making that request wait on it.
    // A model counts as active while it's still loading (`activeModelIds`), so
    // Unload shows then too -- the slot is never empty mid-load, and unloading
    // a loading model cancels the load (the server kills the instance).
    // Sleeping counts as not active: its memory is already freed, so Load.
    if server.activeModelIds.contains(model.id) {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Unload", symbol: "eject"
      ) { _ in
        // Keep this action one-way, even if the model unloads before the click.
        server.unloadModel(model)
      }))
    } else {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Load", symbol: "play"
      ) { _ in
        // One-way like Unload: a click that lands after the model started
        // loading by other means just re-requests the same load.
        server.loadModel(model)
      }))
    }
    // Disk footprint rides the Delete row -- it's the one place the number
    // informs a decision (how much space deleting reclaims).
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "Delete", symbol: "trash",
      detail: model.totalSize, confirmTitle: "Click again to confirm"
    ) { _ in
      actionHandler.delete(model: model)
    }))
  }
}
