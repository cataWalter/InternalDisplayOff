import Foundation
import Combine

struct DisplayScene: Identifiable, Codable {
    let id: String
    var name: String
    var state: [String: Bool]  // String(CGDirectDisplayID) -> isEnabled
}

class SceneManager: ObservableObject {
    static let shared = SceneManager()

    @Published var userScenes: [DisplayScene] = []

    private let defaultsKey = "SavedUserScenes"

    private init() {
        loadFromUserDefaults()
    }

    // Returns the scene whose on/off state exactly matches all current displays.
    func matchedScene(displays: [DisplayState], among scenes: [DisplayScene]) -> DisplayScene? {
        scenes.first { scene in
            displays.allSatisfy { d in scene.state[String(d.id)] == d.isEnabled }
        }
    }

    func save(_ scene: DisplayScene) {
        userScenes.append(scene)
        saveToUserDefaults()
    }

    func rename(_ id: String, to name: String) {
        if let idx = userScenes.firstIndex(where: { $0.id == id }) {
            userScenes[idx].name = name
            saveToUserDefaults()
        }
    }

    func delete(_ id: String) {
        userScenes.removeAll { $0.id == id }
        saveToUserDefaults()
    }

    private func loadFromUserDefaults() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([DisplayScene].self, from: data) else { return }
        userScenes = decoded
    }

    private func saveToUserDefaults() {
        guard let data = try? JSONEncoder().encode(userScenes) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
