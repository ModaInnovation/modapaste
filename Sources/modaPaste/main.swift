import AppKit
import ModaAppCore
import ModaDesign

ModaTheme.registerBrandFont()

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated {
    ModaAppearancePreference.shared.applyToApplication()
    return PasteController()
}
application.delegate = controller
application.run()
