import AppKit
import Foundation

extension EQBarController {
  // MARK: - Audio Unit plugins

  public func addPlugin(_ descriptor: PluginDescriptor) {
    let setting = PluginSetting(descriptor: descriptor)
    settings.plugins.append(setting)
    scheduleSave()
    notify()
    load(setting)
  }

  public func removePlugin(id: UUID) {
    settings.plugins.removeAll { $0.id == id }
    loadedPlugins[id] = nil      // a retired snapshot keeps it alive until the audio thread is done with it
    releaseMemoryAfterCollect = true
    pluginErrors[id] = nil
    publish()
    scheduleSave()
    notify()
  }

  public func movePlugin(id: UUID, by offset: Int) {
    guard let index = settings.plugins.firstIndex(where: { $0.id == id }) else { return }
    let target = max(0, min(settings.plugins.count - 1, index + offset))
    guard target != index else { return }
    update { s in s.plugins.insert(s.plugins.remove(at: index), at: target) }
  }

  public func setPluginBypassed(id: UUID, _ bypassed: Bool) {
    update { s in
      if let i = s.plugins.firstIndex(where: { $0.id == id }) { s.plugins[i].bypassed = bypassed }
    }
  }

  public func capturePluginStates() {
    for i in settings.plugins.indices {
      if let plugin = loadedPlugins[settings.plugins[i].id], let state = plugin.stateData() {
        settings.plugins[i].state = state
      }
    }
    scheduleSave()
  }

  func loadPlugins() {
    for setting in settings.plugins { load(setting) }
  }

  func load(_ setting: PluginSetting) {
    HostedPlugin.instantiate(setting.descriptor) { [weak self] result in
      guard let self, let current = self.settings.plugins.first(where: { $0.id == setting.id }) else { return }
      switch result {
      case .success(let plugin):
        plugin.restore(current.state)
        self.loadedPlugins[setting.id] = plugin
        self.pluginErrors[setting.id] = nil
        if let context = self.context {
          do { try plugin.prepare(sampleRate: context.sampleRate) } catch { self.pluginErrors[setting.id] = "\(error)" }
        }
        self.publish()
      case .failure(let error):
        self.pluginErrors[setting.id] = "\(error)"
      }
      self.notify()
    }
  }

  /// Called after a rebuild, when no snapshot that references the plugins is live.
  func preparePlugins() {
    guard let context else { return }
    for (id, plugin) in loadedPlugins {
      do { try plugin.prepare(sampleRate: context.sampleRate) } catch { pluginErrors[id] = "\(error)" }
    }
  }
}
