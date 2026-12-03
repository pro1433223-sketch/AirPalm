import AppKit
import ApplicationServices
import Carbon

// Applies the speed gain to an unclamped aim, then clamps to the screen.
// The gain must scale the aim before clamping: scaling an already-clamped
// value would make every speed below 1x unable to reach the screen edges.
// (From musubipapi/airpointer#9 by slibertiny.)
func pointerAim(_ point: [Double], speed: Double) -> CGPoint {
    CGPoint(x: min(1, max(0, 0.5 + (point[0]-0.5)*speed)),
            y: min(1, max(0, 0.5 + (point[1]-0.5)*speed)))
}

func screenPoint(_ normalized: CGPoint, bounds: CGRect) -> CGPoint {
    CGPoint(x: bounds.minX + 1 + normalized.x * (bounds.width - 2),
            y: bounds.minY + 1 + normalized.y * (bounds.height - 2))
}

final class App: NSObject, NSApplicationDelegate {
    var statusBar:StatusBarController?
    lazy var hud=ControlHUD()
    var hudPhase=HomeControlPhase.needsInputs
    var macAudioProtectionItem:NSMenuItem?
    var macAudioProtectionEnabled=true
    var closedCaseOwnsInput=false
    lazy var calibrator = CaseCalibrator()
    // Persisted pointer prefs. Settings UI and sessions read/write this value; no invisible AppKit controls.
    var pointerSettings=PointerSettingsState.loadPersisted()
    var closedCaseSession:ClosedCaseSession?
    var tapTestWindow:TapTestWindow?
    var setupTaps=SetupTaps()
    // Set when the person backs out of closed-case calibration, so the dots don't reopen on the next tick.
    var closedCalibrationDeclined=false
    // Paired AirPods Pro, refreshed when Settings opens.
    var closedCasePairs:[ClosedCaseAirPods]=[]
    var timer: Timer?
    var quitSignalSources:[DispatchSourceSignal]=[]
    var homeMenuItems:[NSMenuItem]=[]
    var disconnectMenuItem:NSMenuItem?
    var home:AirPalmHome?
    let homePreview=AimPadView()
    var homePhase=HomeControlPhase.needsInputs
    var setup:SetupAssistant?
    var setupStepToReopen:Int?
    var notch:NotchFlow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.global(qos: .utility).async { pruneClosedCaseSessions(in: ClosedCaseSession.pointerSessions, keeping: ClosedCaseSession.keptSessions) }
        NSApp.setActivationPolicy(.regular)
        if let url=Bundle.main.url(forResource:"AppIcon",withExtension:"icns"),let icon=NSImage(contentsOf:url){
            NSApp.applicationIconImage=icon
            NSApp.dockTile.display()
        }
        refreshScreenList()
        calibrator.onCancel = { [weak self] in
            if self?.closedCaseSession?.isActive == true { self?.closedCalibrationDeclined = true; self?.refreshHome() }
        }
        CursorSize.shared.restore()
        AudioOutputGuard.shared.restoreAfterCrash()
        installQuitSignalHandlers()
        setupMenu()
        installNotch()
        let stateTimer=Timer(timeInterval:0.08,repeats:true){[weak self] _ in self?.checkState()}
        RunLoop.main.add(stateTimer,forMode:.common);timer=stateTimer
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        if needsSetup{showSetup()}
        else{showHome();DispatchQueue.main.asyncAfter(deadline:.now()+0.8){LoginItem.offerIfNeeded()}}
    }

    @objc func recalibrate() {
        if let session=closedCaseSession,session.isActive{closedCalibrationDeclined=false;session.recalibrate();return}
        // Calibration captures from the closed case, so it needs a connection first.
        pause();showHome();home?.setNotice("请先连接 AirPods，再重新校准。")
    }
    func refreshScreenList() {
        pointerSettings.screen=PointerSettingsState.screenIndex(chosen:pointerSettings.screenID,current:pointerSettings.screen,in:NSScreen.screens.map(\.displayID))
    }
    @objc func screensChanged() {
        pause("显示器配置已变化。准备好后可继续。"); refreshScreenList(); pointerSettings.persist()
        closedCaseSession?.refreshDisplays(selecting: pointerSettings.screen)
    }
    @objc func willSleep() { pause(); calibrator.disconnected() }

    func setupMenu() {
        let main=NSMenu()
        func addMenu(_ title:String)->NSMenu {
            let menu=NSMenu(title:title),item=NSMenuItem(title:title,action:nil,keyEquivalent:"")
            item.submenu=menu;main.addItem(item);return menu
        }
        func item(_ title:String,_ action:Selector,_ key:String="")->NSMenuItem {
            let value=NSMenuItem(title:title,action:action,keyEquivalent:key);value.target=self;return value
        }
        let appMenu=addMenu("AirPalm")
        appMenu.addItem(withTitle:"关于 AirPalm",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:"")
        appMenu.addItem(.separator())
        appMenu.addItem(item("设置…",#selector(openHomeSettings),","))
        appMenu.addItem(item("训练双敲…",#selector(teachTap)))
        appMenu.addItem(item("重新运行设置向导…",#selector(runSetupAgain)))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle:"隐藏 AirPalm",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        let others=appMenu.addItem(withTitle:"隐藏其他应用",action:#selector(NSApplication.hideOtherApplications(_:)),keyEquivalent:"h");others.keyEquivalentModifierMask=[.command,.option]
        appMenu.addItem(withTitle:"全部显示",action:#selector(NSApplication.unhideAllApplications(_:)),keyEquivalent:"")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle:"退出 AirPalm",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let file=addMenu("文件")
        let start=item("开始控制光标",#selector(homeMenuControl));file.addItem(start);homeMenuItems.append(start)
        file.addItem(item("重新居中",#selector(homeMenuRecenter),"r"))
        file.addItem(item("重新校准…",#selector(recalibrate)))
        let disconnect=item("断开连接",#selector(disconnectClosedCase));file.addItem(disconnect);disconnectMenuItem=disconnect
        file.addItem(.separator())
        let developer=NSMenu(title:"开发者"),developerItem=NSMenuItem(title:"开发者",action:nil,keyEquivalent:"")
        developerItem.submenu=developer;file.addItem(developerItem)
        let macAudio=item("在 Mac 上播放音频",#selector(toggleMacAudioProtection));macAudio.state = .on
        developer.addItem(macAudio);macAudioProtectionItem=macAudio
        developer.addItem(item("双敲点击测试…",#selector(showTapTest)))
        let edit=addMenu("编辑")
        edit.addItem(withTitle:"撤销",action:Selector(("undo:")),keyEquivalent:"z")
        let redo=edit.addItem(withTitle:"重做",action:Selector(("redo:")),keyEquivalent:"z");redo.keyEquivalentModifierMask=[.command,.shift]
        edit.addItem(.separator())
        edit.addItem(withTitle:"剪切",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"复制",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"粘贴",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"全选",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        let view=addMenu("显示")
        view.addItem(item("光标",#selector(showPointerPage),"1"))
        let windows=addMenu("窗口")
        windows.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windows.addItem(withTitle:"关闭",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        windows.addItem(.separator())
        windows.addItem(item("AirPalm",#selector(showWindow),"0"))
        NSApp.windowsMenu=windows
        NSApp.mainMenu=main
        installStatusBar()
    }
    @objc func showWindow() {
        NSApp.unhide(nil)
        if setup != nil || setupStepToReopen != nil || needsSetup {
            showSetup(at:setupStepToReopen)
        }else{showHome()}
    }
    func applicationDockMenu(_ sender:NSApplication)->NSMenu? {
        let menu=NSMenu()
        let show=menu.addItem(withTitle:"显示 AirPalm 窗口",action:#selector(showWindow),keyEquivalent:"")
        show.target=self
        return menu
    }
    @objc func toggleMacAudioProtection(){
        macAudioProtectionEnabled.toggle()
        macAudioProtectionItem?.state=macAudioProtectionEnabled ? .on:.off
        AudioOutputGuard.shared.protects=macAudioProtectionEnabled
    }
    @objc func showTapTest(){
        if tapTestWindow==nil{tapTestWindow=TapTestWindow{[weak self] in self?.closedCaseSession}}
        tapTestWindow?.show()
    }
    func pause(_ reason:String="已暂停") {
        let wasActive=closedCaseSession?.isActive == true
        closedCaseSession?.pause(reason)
        if wasActive{homePhase = .paused(reason)}
    }
    func checkState() {
        guard !closedCaseOwnsInput else{return}
        refreshHome();refreshSetup();refreshStatusBar()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    // A popover, test or calibration window can also be visible when the main window is closed.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }
    // SIGTERM, SIGINT and SIGHUP (kill, Ctrl-C, a closing terminal) would end the app without applicationWillTerminate, leaving
    // the cursor enlarged and the AirPods audio moved. Turn them into a normal quit so the same cleanup runs.
    private func installQuitSignalHandlers() {
        for number in [SIGTERM,SIGINT,SIGHUP] {
            signal(number,SIG_IGN)
            let source=DispatchSource.makeSignalSource(signal:number,queue:.main)
            source.setEventHandler{NSApp.terminate(nil)}
            source.resume()
            quitSignalSources.append(source)
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        closedCaseSession?.shutdown()
        CursorSize.shared.restore()
        timer?.invalidate()
        calibrator.disconnected()
        AudioOutputGuard.shared.stop()
    }
}

@main
struct AirPalmMain {
static func main() {
if CommandLine.arguments.contains("--check-paired-airpods") {
    guard let survey=ClosedCaseAirPods.parse(FileHandle.standardInput.readDataToEndOfFile()) else{
        fputs("Could not read the Mac's paired AirPods from system_profiler JSON.\n",stderr)
        exit(1)
    }
    for pair in survey.pairs where ClosedCaseAirPods.airPods5Products.contains(pair.productID) {
        print(String(format:"0x%04X",Int(pair.productID)),pair.model,pair.connected ? "connected":"paired, disconnected")
    }
} else if CommandLine.arguments.contains("--unregister-login-item") {
    // Used by the uninstall script to remove the login item before the app is deleted.
    exit(LoginItem.set(false) ? 0:1)
} else if CommandLine.arguments.contains("--check-audio-output-policy") {
    runAudioOutputPolicyChecks()
} else if let index=CommandLine.arguments.firstIndex(of:"--check-closed-case-tap") {
    let fixtures=CommandLine.arguments.indices.contains(index+1) ? URL(fileURLWithPath:CommandLine.arguments[index+1]):nil
    do{try runClosedCaseTapChecks(fixtures:fixtures)}catch{fputs("Closed-case tap check failed: \(error.localizedDescription)\n",stderr);exit(1)}
} else if CommandLine.arguments.contains("--check-closed-case-native") {
    do{try runClosedCaseNativeChecks()}catch{fputs("Closed-case native check failed: \(error.localizedDescription)\n",stderr);exit(1)}
} else if CommandLine.arguments.contains("--check-home") {
    do{try runHomeChecks()}catch{fputs("Home check failed: \(error.localizedDescription)\n",stderr);exit(1)}
} else if CommandLine.arguments.contains("--check-pointer-settings") {
    do{try runPointerSettingsChecks()}catch{fputs("Pointer settings check failed: \(error.localizedDescription)\n",stderr);exit(1)}
} else if CommandLine.arguments.contains("--self-test") {
    runAudioOutputPolicyChecks()
    let bounds = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    selfCheck(screenPoint(CGPoint(x: 0.5, y: 0.5), bounds: bounds) == CGPoint(x: -960, y: 540))
    selfCheck(screenPoint(.zero, bounds: bounds) == CGPoint(x: -1919, y: 1))
    selfCheck(screenPoint(CGPoint(x: 1, y: 1), bounds: bounds) == CGPoint(x: -1, y: 1079))
    // Every speed must still reach all four edges, given enough rotation. (musubipapi/airpointer#9)
    for speed in [0.4, 0.7, 1.0, 1.4, 2.4] {
        let far = 0.5 + 0.5/speed
        selfCheck(pointerAim([far, far], speed: speed) == CGPoint(x: 1, y: 1))
        selfCheck(pointerAim([1-far, 1-far], speed: speed) == CGPoint(x: 0, y: 0))
        selfCheck(pointerAim([0.5, 0.5], speed: speed) == CGPoint(x: 0.5, y: 0.5))
    }
    selfCheck(pointerAim([1, 1], speed: 0.7) == CGPoint(x: 0.85, y: 0.85))
    selfCheck(pointerAim([1.8, 1.8], speed: 0.7) == CGPoint(x: 1, y: 1))
    runPoseChecks()
    do{try runPointerSettingsChecks()}catch{fputs("Pointer settings check failed: \(error.localizedDescription)\n",stderr);exit(1)}
    do{try runClosedCaseStageChecks()}catch{fputs("Closed-case stage check failed: \(error.localizedDescription)\n",stderr);exit(1)}
    do{try runClosedCaseTapChecks(fixtures:nil)}catch{fputs("Closed-case tap check failed: \(error.localizedDescription)\n",stderr);exit(1)}
    do{try runTapTestChecks()}catch{fputs("Tap test check failed: \(error.localizedDescription)\n",stderr);exit(1)}
    print("PASS: audio output policy, screen mapping, pose math, pointer settings, session stages, closed-case tap detection and the tap test")
} else {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.run()
}

}
}
