import CarPlay
import UIKit

/// CarPlay "driving task" screen: one information template with the ride
/// summary and start / pause / resume / finish controls.
///
/// Apple's driving-task rules allow no custom map and no periodic refresh
/// faster than every 10 seconds, so this shows distance and duration only.
@objc(RideAtlasCarPlaySceneDelegate)
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
  private static let refreshInterval: TimeInterval = 10

  private var interfaceController: CPInterfaceController?
  private var template: CPInformationTemplate?
  private var timer: Timer?
  private var renderedKey: String?
  private var isBusy = false
  private var notice: String?

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    self.interfaceController = interfaceController
    let template = CPInformationTemplate(
      title: "RideAtlas", layout: .leading, items: makeItems(), actions: makeActions())
    self.template = template
    renderedKey = currentKey
    interfaceController.setRootTemplate(template, animated: false, completion: { _, _ in })

    CarPlayBridge.shared.connect { [weak self] in self?.render(force: false) }
    timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) {
      [weak self] _ in
      self?.refreshValues()
    }
  }

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    CarPlayBridge.shared.disconnect()
    timer?.invalidate()
    timer = nil
    template = nil
    self.interfaceController = nil
    renderedKey = nil
    notice = nil
    isBusy = false
  }

  // MARK: - Rendering

  private var snapshot: CarPlayBridge.Snapshot { CarPlayBridge.shared.snapshot }
  private var copy: CarPlayCopy { CarPlayCopy(snapshot.languageCode) }

  /// Changes that alter the controls; values alone wait for the timer.
  private var currentKey: String {
    "\(CarPlayBridge.shared.isReady)|\(snapshot.state.rawValue)|\(snapshot.languageCode)|\(isBusy)|\(notice ?? "")"
  }

  private func render(force: Bool) {
    guard let template else { return }
    let key = currentKey
    guard force || key != renderedKey else { return }
    renderedKey = key
    template.items = makeItems()
    template.actions = makeActions()
  }

  private func refreshValues() {
    guard let template, snapshot.state != .idle, !isBusy else { return }
    template.items = makeItems()
  }

  private func makeItems() -> [CPInformationItem] {
    let copy = self.copy
    guard CarPlayBridge.shared.isReady else {
      return [CPInformationItem(title: copy.status, detail: copy.loading)]
    }
    let s = snapshot
    if s.state == .idle {
      return [CPInformationItem(title: copy.status, detail: notice ?? copy.idle)]
    }
    let status: String
    if s.state == .paused {
      status = copy.paused
    } else {
      status = s.isAutoPaused ? copy.autoPaused : copy.recording
    }
    var items = [
      CPInformationItem(title: copy.status, detail: status),
      CPInformationItem(title: copy.distance, detail: String(format: "%.1f km", s.distanceKm)),
      CPInformationItem(title: copy.duration, detail: copy.durationText(s.durationSeconds)),
    ]
    if let altitude = s.altitudeMeters, altitude.isFinite {
      items.append(CPInformationItem(title: copy.altitude, detail: "\(Int(altitude.rounded())) m"))
    }
    return items
  }

  private func makeActions() -> [CPTextButton] {
    guard CarPlayBridge.shared.isReady, !isBusy else { return [] }
    let copy = self.copy
    switch snapshot.state {
    case .idle:
      return [button(copy.start, style: .confirm) { $0.run("start") }]
    case .recording:
      return [
        button(copy.pause, style: .normal) { $0.run("pause") },
        button(copy.finish, style: .cancel) { $0.confirmFinish() },
      ]
    case .paused:
      return [
        button(copy.resume, style: .confirm) { $0.run("resume") },
        button(copy.finish, style: .cancel) { $0.confirmFinish() },
      ]
    }
  }

  private func button(
    _ title: String, style: CPTextButtonStyle,
    _ action: @escaping (CarPlaySceneDelegate) -> Void
  ) -> CPTextButton {
    CPTextButton(title: title, textStyle: style) { [weak self] _ in
      guard let self else { return }
      action(self)
    }
  }

  // MARK: - Commands

  private func run(_ command: String) {
    guard !isBusy else { return }
    isBusy = true
    notice = nil
    render(force: true)
    CarPlayBridge.shared.send(command) { [weak self] result in
      guard let self else { return }
      self.isBusy = false
      let copy = self.copy
      switch result {
      case "ok", "busy":
        break
      case "saved":
        self.notice = copy.saved
      case "empty":
        self.notice = copy.empty
      case "permission":
        self.showAlert(copy.permission)
      case "serviceDisabled":
        self.showAlert(copy.serviceDisabled)
      default:
        self.showAlert(copy.error)
      }
      self.render(force: true)
    }
  }

  private func confirmFinish() {
    let copy = self.copy
    let confirm = CPAlertAction(title: copy.finishConfirm, style: .default) { [weak self] _ in
      self?.dismissModal()
      self?.run("finish")
    }
    let cancel = CPAlertAction(title: copy.cancel, style: .cancel) { [weak self] _ in
      self?.dismissModal()
    }
    present(
      CPActionSheetTemplate(
        title: copy.finishQuestion, message: copy.finishHint, actions: [confirm, cancel]))
  }

  private func showAlert(_ message: String) {
    let ok = CPAlertAction(title: copy.ok, style: .default) { [weak self] _ in
      self?.dismissModal()
    }
    present(CPAlertTemplate(titleVariants: [message], actions: [ok]))
  }

  // Passing a completion handler keeps CarPlay from throwing on failure.
  private func present(_ modal: CPTemplate) {
    guard let interfaceController else { return }
    if interfaceController.presentedTemplate != nil {
      interfaceController.dismissTemplate(animated: false) { _, _ in
        interfaceController.presentTemplate(modal, animated: true, completion: { _, _ in })
      }
    } else {
      interfaceController.presentTemplate(modal, animated: true, completion: { _, _ in })
    }
  }

  private func dismissModal() {
    guard let interfaceController, interfaceController.presentedTemplate != nil else { return }
    interfaceController.dismissTemplate(animated: true, completion: { _, _ in })
  }
}

/// CarPlay copy in the app's three languages. Error text states the
/// condition without telling the driver to use the phone (CarPlay rule).
struct CarPlayCopy {
  private let code: String
  init(_ code: String) { self.code = code }

  private func t(_ tr: String, _ en: String, _ de: String) -> String {
    switch code {
    case "en": return en
    case "de": return de
    default: return tr
    }
  }

  var status: String { t("Durum", "Status", "Status") }
  var loading: String { t("Hazırlanıyor…", "Preparing…", "Wird vorbereitet…") }
  var idle: String { t("Kayıt yok", "Not recording", "Keine Aufzeichnung") }
  var recording: String { t("Kaydediliyor", "Recording", "Aufzeichnung läuft") }
  var paused: String { t("Duraklatıldı", "Paused", "Pausiert") }
  var autoPaused: String { t("Beklemede", "Stopped", "Angehalten") }
  var distance: String { t("Mesafe", "Distance", "Strecke") }
  var duration: String { t("Süre", "Duration", "Dauer") }
  var altitude: String { t("Rakım", "Altitude", "Höhe") }
  var start: String { t("Kayda başla", "Start recording", "Aufzeichnung starten") }
  var pause: String { t("Duraklat", "Pause", "Pause") }
  var resume: String { t("Devam et", "Resume", "Fortsetzen") }
  var finish: String { t("Bitir", "Finish", "Beenden") }
  var finishQuestion: String { t("Kayıt bitirilsin mi?", "Finish recording?", "Aufzeichnung beenden?") }
  var finishHint: String {
    t("Rota otomatik bir adla kaydedilir.", "The route is saved with an automatic name.",
      "Die Route wird mit einem automatischen Namen gespeichert.")
  }
  var finishConfirm: String { t("Bitir ve kaydet", "Finish and save", "Beenden und speichern") }
  var cancel: String { t("Vazgeç", "Cancel", "Abbrechen") }
  var ok: String { t("Tamam", "OK", "OK") }
  var saved: String { t("Rota kaydedildi", "Route saved", "Route gespeichert") }
  var empty: String { t("Kaydedilecek nokta yok", "No points to save", "Keine Punkte zum Speichern") }
  var permission: String {
    t("RideAtlas için “Her zaman” konum izni gerekli",
      "RideAtlas needs “Always” location access",
      "RideAtlas benötigt Standortzugriff „Immer“")
  }
  var serviceDisabled: String {
    t("Konum servisleri kapalı", "Location services are off", "Ortungsdienste sind aus")
  }
  var error: String {
    t("İşlem tamamlanamadı", "That didn't work", "Das hat nicht geklappt")
  }

  func durationText(_ seconds: Int) -> String {
    let minutes = max(0, seconds) / 60
    let h = minutes / 60
    let m = minutes % 60
    let hUnit = t("sa", "h", "Std.")
    let mUnit = t("dk", "min", "Min.")
    return h > 0 ? "\(h) \(hUnit) \(m) \(mUnit)" : "\(m) \(mUnit)"
  }
}
