import Foundation

/// Per-model load state as reported by llama-server's `/models` endpoint.
enum ModelLoadState: String, Equatable {
  case loaded
  case loading
  case sleeping
  case unloaded
  /// The model's last load attempt exited with an error (an unknown
  /// architecture on an older engine, a corrupt file, ...). The router reports
  /// this as `unloaded` plus `failed: true`, and keeps it until the next load
  /// attempt -- so the menu can say the load failed instead of silently
  /// showing an idle model.
  case failed
}

/// HTTP client for communicating with llama-server's REST API.
/// Encapsulates request building and response parsing for server endpoints.
struct LlamaServerAPI {
  private let apiKey: String?

  /// Capture the keys the process was launched with, not defaults that may
  /// have changed while that process is still running.
  init(
    arguments: [String] = [], environment: [String: String] = [:], workingDirectory: String = "."
  ) {
    func fileKey(_ path: String?) -> String? {
      guard let path else { return nil }
      let base = URL(fileURLWithPath: workingDirectory, isDirectory: true)
      let url = URL(fileURLWithPath: path, relativeTo: base)
      guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
      return contents.components(separatedBy: "\n").first { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    for (index, argument) in arguments.enumerated() where index + 1 < arguments.count {
      switch argument.replacingOccurrences(of: "_", with: "-") {
      case "--api-key":
        if let key = Self.firstKey(arguments[index + 1]) {
          apiKey = key
          return
        }
      case "--api-key-file":
        if let key = fileKey(arguments[index + 1]) {
          apiKey = key
          return
        }
      default:
        break
      }
    }
    apiKey =
      Self.firstKey(environment["LLAMA_API_KEY"] ?? "")
      ?? fileKey(environment["LLAMA_ARG_API_KEY_FILE"])
  }

  /// Match llama.cpp's CSV key list, including quoted commas and doubled quotes.
  private static func firstKey(_ value: String) -> String? {
    let characters = Array(value)
    var field = ""
    var quoted = false
    var index = 0
    while index < characters.count {
      let character = characters[index]
      if character == "\"" {
        if !quoted {
          if field.isEmpty { quoted = true } else { field.append(character) }
        } else if index + 1 < characters.count && characters[index + 1] == "\"" {
          field.append(character)
          index += 1
        } else {
          quoted = false
        }
      } else if character == "," && !quoted {
        if !field.isEmpty { return field }
      } else {
        field.append(character)
      }
      index += 1
    }
    return field.isEmpty ? nil : field
  }

  // MARK: - Public API

  /// Requests the server to load a model by ID.
  /// Returns true if the request was sent successfully.
  func loadModel(id: String) async -> Bool {
    await post(endpoint: "models/load", body: ["model": id])
  }

  /// Requests the server to unload a model by ID.
  /// Returns true if the server acknowledged the request.
  func unloadModel(id: String) async -> Bool {
    await post(endpoint: "models/unload", body: ["model": id])
  }

  /// Asks the router server to re-read models.ini and reconcile its model list
  /// in place (`GET /models?reload=1`). The server only unloads models whose
  /// entry was removed or changed -- untouched models stay resident.
  /// Returns true if the server acknowledged the request.
  func reloadModels() async -> Bool {
    await get(endpoint: "models?reload=1") != nil
  }

  /// Fetches the current status of all models.
  /// Returns a dictionary mapping model IDs to their load state.
  /// Unknown or missing states are treated as `.unloaded`.
  func fetchModelStatuses() async -> [String: ModelLoadState]? {
    guard let data = await get(endpoint: "models") else { return nil }

    guard let response = try? JSONDecoder().decode(ModelsResponse.self, from: data) else {
      return nil
    }

    return response.data.reduce(into: [String: ModelLoadState]()) { dict, item in
      if item.status?.failed == true {
        dict[item.id] = .failed
      } else {
        dict[item.id] = item.status.flatMap { ModelLoadState(rawValue: $0.value) } ?? .unloaded
      }
    }
  }

  // MARK: - Private Helpers

  // Always loopback + the current effective port -- read live so a runtime port
  // change is picked up without recreating the client. Every engine at or above
  // `floorVersion` listens on loopback even when also bound to a specific IP.
  private var baseUrl: String { "http://127.0.0.1:\(LlamaServer.port)" }

  /// A session that never caches.
  ///
  /// Every endpoint here either reports live server state or has a side effect
  /// (`?reload=1`), so a cached response is always wrong -- and a cached 200 is
  /// worse than an error, because the caller reads it as "the server did the
  /// thing". `llama serve` sends no cache headers at all, which leaves the
  /// decision to CFNetwork's heuristics; the shared cache has been seen holding
  /// entries for these URLs. Opting out is cheaper than relying on that
  /// heuristic staying favourable.
  private static let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    return URLSession(configuration: config)
  }()

  /// Sends a GET request and returns the response data.
  private func get(endpoint: String) async -> Data? {
    guard let url = URL(string: "\(baseUrl)/\(endpoint)") else { return nil }
    var request = URLRequest(url: url)
    request.timeoutInterval = 2.0
    return await send(request)
  }

  /// Sends a POST request with JSON body.
  /// Returns true if the request succeeded (200 status).
  private func post(endpoint: String, body: [String: Any]) async -> Bool {
    guard let url = URL(string: "\(baseUrl)/\(endpoint)") else { return false }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    return await send(request) != nil
  }

  private func send(_ request: URLRequest) async -> Data? {
    var request = request
    if let apiKey {
      request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    do {
      let (data, response) = try await Self.session.data(for: request)
      guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
      return data
    } catch {
      return nil
    }
  }

  // MARK: - Response Types

  private struct ModelsResponse: Decodable {
    struct ModelData: Decodable {
      let id: String
      let status: ModelStatus?
    }
    struct ModelStatus: Decodable {
      let value: String
      /// Set (with `value` = "unloaded") when the model's instance exited
      /// with a non-zero code. Absent otherwise.
      let failed: Bool?
    }
    let data: [ModelData]
  }
}
