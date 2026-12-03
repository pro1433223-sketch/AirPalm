import AppKit
import ServiceManagement

// "登录时打开", using the app's own login item (System Settings > General > Login Items).
// Offered once, right after AirPods setup finishes (or on the next launch for a setup finished earlier),
// and switchable any time in Settings.
enum LoginItem {
    static let askedKey="loginItemAsked"
    static var isEnabled:Bool{SMAppService.mainApp.status == .enabled}
    static var needsApproval:Bool{SMAppService.mainApp.status == .requiresApproval}

    @discardableResult static func set(_ on:Bool)->Bool{
        do{
            if on{try SMAppService.mainApp.register()}else{try SMAppService.mainApp.unregister()}
            return true
        }catch{
            NSLog("AirPalm login item change failed: \(error.localizedDescription)")
            return false
        }
    }

    // Asks once. Does nothing if it was asked before or is already on.
    static func offerIfNeeded(){
        let defaults=UserDefaults.standard
        guard defaults.bool(forKey:"setupComplete"),!defaults.bool(forKey:askedKey) else{return}
        defaults.set(true,forKey:askedKey)
        guard !isEnabled else{return}
        let alert=NSAlert()
        alert.messageText="登录时打开 AirPalm？"
        alert.informativeText="每次登录时，AirPalm 会在菜单栏启动，可用 fn ⌃ 操作。随时可以在设置中更改。"
        alert.addButton(withTitle:"登录时打开")
        alert.addButton(withTitle:"暂不")
        NSApp.activate(ignoringOtherApps:true)
        if alert.runModal() == .alertFirstButtonReturn{set(true)}
    }
}
