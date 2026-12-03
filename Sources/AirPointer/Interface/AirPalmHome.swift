import AppKit

// The closed-case steps between connecting and ready: shut the lid, turn the
// case upright while it settles, then point at the calibration dots.
enum ClosedCaseStep:Equatable {case openLid,closeLid,turnUpright,holdStill,calibrate,recenter}
enum HomeControlPhase:Equatable {case needsInputs,connecting,needsAccessibility,ready,running,paused(String),closedCase(ClosedCaseStep)}

extension NSScreen {
    // Stays the same across unplugging and reordering, unlike the place in NSScreen.screens.
    var displayID:String? {
        guard let number=deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid=CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else{return nil}
        return CFUUIDCreateString(nil,uuid) as String
    }
}

struct PointerSettingsState:Equatable {
    var screens:[String]=[]
    var screen=0
    // The display someone picked in Settings. While it's unplugged the pointer uses another, and this waits for it to return.
    var screenID:String?=nil
    // Paired AirPods Pro by name; -1 until one is chosen among several.
    var pairs:[String]=[]
    var pair=0
    var speed=1.0
    var clickSound=true
    // The way this person's taps push the sensor, when setup learned one other than the usual.
    var tapDirection:[Double]?=nil
    var tapCadence:Double?=nil

    // Slider legacy: 10…60 stored as pointerSensitivity; speed is that value / 25.
    private static let sensitivityKey="pointerSensitivity"
    private static let clickSoundKey="tapClickSound"
    private static let tapDirectionKey="tapDirection"
    private static let tapCadenceKey="tapCadence"
    private static let screenKey="pointerScreen"
    private static let screenIDKey="pointerScreenID"

    static func screenIndex(chosen:String?,current:Int,in displays:[String?])->Int {
        if let chosen,let found=displays.firstIndex(of:chosen){return found}
        return max(0,min(current,displays.count-1))
    }

    static func loadPersisted()->PointerSettingsState {
        var value=PointerSettingsState()
        if let saved=UserDefaults.standard.object(forKey:sensitivityKey) as? Double,saved.isFinite{
            value.speed=min(60,max(10,saved))/25
        }
        value.clickSound=UserDefaults.standard.object(forKey:clickSoundKey) as? Bool ?? true
        value.tapDirection=(UserDefaults.standard.array(forKey:tapDirectionKey) as? [Double]).flatMap{$0.count==3 ? $0:nil}
        if value.tapDirection != nil,let cadence=UserDefaults.standard.object(forKey:tapCadenceKey) as? Double,
           ClosedCaseTapTiming.trainingInterval.contains(cadence){value.tapCadence=cadence}
        if let saved=UserDefaults.standard.object(forKey:screenKey) as? Int{value.screen=max(0,saved)}
        value.screenID=UserDefaults.standard.string(forKey:screenIDKey)
        return value
    }

    mutating func clampSpeed(){speed=min(60,max(10,speed*25))/25}

    func persist(){
        UserDefaults.standard.set(min(60,max(10,speed*25)),forKey:Self.sensitivityKey)
        UserDefaults.standard.set(clickSound,forKey:Self.clickSoundKey)
        if let tapDirection{UserDefaults.standard.set(tapDirection,forKey:Self.tapDirectionKey)}else{UserDefaults.standard.removeObject(forKey:Self.tapDirectionKey)}
        if let tapCadence{UserDefaults.standard.set(tapCadence,forKey:Self.tapCadenceKey)}else{UserDefaults.standard.removeObject(forKey:Self.tapCadenceKey)}
        UserDefaults.standard.set(screen,forKey:Self.screenKey)
        if let screenID{UserDefaults.standard.set(screenID,forKey:Self.screenIDKey)}else{UserDefaults.standard.removeObject(forKey:Self.screenIDKey)}
    }
}

func runPointerSettingsChecks()throws {
    let defaults=UserDefaults.standard
    let keys=["pointerSensitivity","tapClickSound","pointerScreen","pointerScreenID","tapDirection","tapCadence"]
    let prior=Dictionary(uniqueKeysWithValues:keys.map{($0,defaults.object(forKey:$0))})
    defer{for key in keys{if let value=prior[key]{defaults.set(value,forKey:key)}else{defaults.removeObject(forKey:key)}}}
    defaults.removeObject(forKey:"pointerSensitivity")
    defaults.removeObject(forKey:"tapClickSound")
    defaults.removeObject(forKey:"pointerScreen")
    defaults.removeObject(forKey:"pointerScreenID")
    defaults.removeObject(forKey:"tapDirection")
    defaults.removeObject(forKey:"tapCadence")
    let fresh=PointerSettingsState.loadPersisted()
    guard fresh.speed==1,fresh.clickSound,fresh.screen==0,fresh.screenID==nil,fresh.tapDirection==nil,fresh.tapCadence==nil else{
        throw LessonError.message("Default pointer settings should be speed 1, click sound on, screen 0.")
    }
    var sample=PointerSettingsState(screen:1,screenID:"side",speed:1.4,clickSound:false,tapDirection:[0.6,0,-0.8],tapCadence:0.31)
    sample.clampSpeed();sample.persist()
    let loaded=PointerSettingsState.loadPersisted()
    guard abs(loaded.speed-1.4)<1e-9,!loaded.clickSound,loaded.screen==1,loaded.screenID=="side",
          loaded.tapDirection==[0.6,0,-0.8],loaded.tapCadence==0.31 else{
        throw LessonError.message("Pointer settings did not round-trip through UserDefaults.")
    }
    // The chosen display wherever it now sits; with it unplugged, a display that exists; with no choice, the same place.
    guard PointerSettingsState.screenIndex(chosen:"side",current:0,in:["main","other","side"])==2,
          PointerSettingsState.screenIndex(chosen:"side",current:2,in:["main","other"])==1,
          PointerSettingsState.screenIndex(chosen:"side",current:1,in:[nil,"other"])==1,
          PointerSettingsState.screenIndex(chosen:nil,current:1,in:["main","other"])==1,
          PointerSettingsState.screenIndex(chosen:"side",current:3,in:[])==0 else{
        throw LessonError.message("The chosen display wasn’t found after the displays changed.")
    }
}

// MARK: - Copy

private struct HomeControlKey:Equatable {let phase:HomeControlPhase;let inputs:Bool}

private func hmCommand(_ phase:HomeControlPhase)->(title:String,hint:String?) {
    switch phase {
    case .needsInputs:return ("连接 AirPods",nil)
    case .connecting:return ("取消","esc")
    case .needsAccessibility:return ("允许",nil)
    case .ready:return ("开始控制光标",PointerShortcut.current.label)
    case .running:return ("暂停",PointerShortcut.current.label)
    case .paused:return ("继续",PointerShortcut.current.label)
    case .closedCase(.openLid):return ("已开盖","Return")
    case .closedCase(.closeLid):return ("已合盖","Return")
    case .closedCase(.turnUpright),.closedCase(.holdStill):return ("取消","esc")
    case .closedCase(.calibrate):return ("开始校准",nil)
    case .closedCase(.recenter):return ("重新居中",nil)
    }
}
private func hmHero(_ phase:HomeControlPhase)->(String,String) {
    switch phase {
    case .needsInputs:return ("连接你的 AirPods","两只耳机都放在盒内。先合盖，点击「连接」后再开盖。")
    case .connecting:return ("正在查找 AirPods…","请暂时保持盒盖打开。")
    case .needsAccessibility:return ("允许控制光标","点击「允许」打开「辅助功能」，将 AirPalm 拖入列表并启用，即可控制光标和点击。")
    case .ready:return ("可以控制光标","把盖好的盒子竖起来，对准屏幕。")
    case .running:return ("正在控制光标","用盒子瞄准目标，轻敲盒正面两下，左键单击一次。")
    case .paused(let reason):return ("已暂停",reason=="已暂停" || reason.isEmpty ? "准备好后可继续。":reason)
    case .closedCase(.openLid):return ("打开盒盖","两只耳机都留在盒内。如果开盖后仍在等待，点「已开盖」。")
    case .closedCase(.closeLid):return ("合上盒盖","两只耳机都留在盒内。合盖后会自动继续，也可按回车键确认。")
    case .closedCase(.turnUpright):return ("竖起充电盒","把盖好的盒子顺时针转 90°，让它竖起来。")
    case .closedCase(.holdStill):return ("放稳充电盒","把盖好的盒子放到平整的表面，静置片刻。")
    case .closedCase(.calibrate):return ("对准校准点","依次对准每个校准点并保持静止。按 Esc 取消。")
    case .closedCase(.recenter):return ("对准屏幕中央","已保存屏幕边缘，只需对准中央点。按 Esc 取消。")
    }
}

// MARK: - Building blocks

// A vertical page column whose full-width rows track the column's width.
private final class PageColumn:NSStackView {
    init(spacing:CGFloat=12) {
        super.init(frame:.zero)
        orientation = .vertical;alignment = .leading;self.spacing=spacing
        translatesAutoresizingMaskIntoConstraints=false
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    func addFull(_ view:NSView) {
        view.translatesAutoresizingMaskIntoConstraints=false
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo:widthAnchor).isActive=true
    }
    // The column pins leading edges, so centered rows sit in a full-width holder.
    func addCentered(_ view:NSView) {
        let holder=NSView();view.translatesAutoresizingMaskIntoConstraints=false;holder.addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo:holder.centerXAnchor),
            view.topAnchor.constraint(equalTo:holder.topAnchor),view.bottomAnchor.constraint(equalTo:holder.bottomAnchor),
            view.leadingAnchor.constraint(greaterThanOrEqualTo:holder.leadingAnchor),
        ])
        addFull(holder)
    }
    func gap(_ value:CGFloat){if let last=arrangedSubviews.last{setCustomSpacing(value,after:last)}}
    @discardableResult func addHeader(_ text:String)->NSTextField {
        gap(24)
        let label=hmEyebrow(text);addFull(label);setCustomSpacing(8,after:label)
        return label
    }
}
private func hmEyebrow(_ text:String)->NSTextField {
    let label=rkLabel(text,11,.semibold,.secondaryLabelColor)
    label.attributedStringValue=NSAttributedString(string:text.uppercased(),attributes:[.font:NSFont.systemFont(ofSize:11,weight:.semibold),.foregroundColor:NSColor.secondaryLabelColor,.kern:0.6])
    label.setAccessibilityLabel(text)
    return label
}
private func hmScrollPage(top:CGFloat=8)->(NSScrollView,PageColumn) {
    let scroll=NSScrollView();scroll.drawsBackground=false;scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
    scroll.borderType = .noBorder;scroll.scrollerStyle = .overlay;scroll.translatesAutoresizingMaskIntoConstraints=false
    let document=RemoteFlipped();document.translatesAutoresizingMaskIntoConstraints=false
    scroll.documentView=document
    let column=PageColumn();document.addSubview(column)
    let clip=scroll.contentView
    NSLayoutConstraint.activate([
        document.leadingAnchor.constraint(equalTo:clip.leadingAnchor),
        document.trailingAnchor.constraint(equalTo:clip.trailingAnchor),
        document.topAnchor.constraint(equalTo:clip.topAnchor),
        column.leadingAnchor.constraint(equalTo:document.leadingAnchor,constant:24),
        column.trailingAnchor.constraint(equalTo:document.trailingAnchor,constant:-24),
        column.topAnchor.constraint(equalTo:document.topAnchor,constant:top),
        column.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-24),
    ])
    return (scroll,column)
}
private func hmRow(_ leading:[NSView],trailing:[NSView]=[],spacing:CGFloat=8)->NSStackView {
    let row=rkHStack(leading+[rkSpacer()]+trailing,spacing:spacing)
    return row
}
private func hmSettingRow(_ title:String,_ caption:String?,_ control:NSView)->NSStackView {
    hmSettingRow(title,detail:caption.map{rkWrap($0,12)},control)
}
private func hmSettingRow(_ title:String,detail:NSView?,_ control:NSView)->NSStackView {
    let text=rkVStack([rkLabel(title,13,.medium)],spacing:2)
    if let detail{text.addArrangedSubview(detail)}
    text.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
    control.setContentHuggingPriority(.required,for:.horizontal)
    let row=rkHStack([text,rkSpacer(),control],spacing:16)
    row.heightAnchor.constraint(greaterThanOrEqualToConstant:44).isActive=true
    return row
}

// A dismissible line at the top of the window for things that went wrong.
private final class NoticeBar:NSView {
    private let text=rkWrap("",12,.labelColor)
    private let icon=rkSymbolView("exclamationmark.circle",13,.secondaryLabelColor)
    private let close=NSButton()
    init() {
        super.init(frame:.zero);translatesAutoresizingMaskIntoConstraints=false
        close.image=rkSymbol("xmark",10,.semibold);close.isBordered=false;close.imagePosition = .imageOnly
        close.contentTintColor = .secondaryLabelColor;close.target=self;close.action=#selector(dismiss)
        close.setAccessibilityLabel("关闭提示")
        // The message takes the width left over, so the dismiss button sits at the trailing edge.
        text.setContentHuggingPriority(.init(1),for:.horizontal);close.setContentHuggingPriority(.required,for:.horizontal)
        let row=rkHStack([icon,text,close],spacing:10);row.alignment = .firstBaseline;row.distribution = .fill
        let surface=RemoteSurface(HomePalette.raised,radius:10)
        rkPin(surface,in:self,insets:NSEdgeInsets(top:4,left:16,bottom:8,right:16))
        rkPin(row,in:surface,insets:NSEdgeInsets(top:10,left:12,bottom:10,right:10))
        isHidden=true
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    func set(_ value:String?) {
        let value=value?.trimmingCharacters(in:.whitespacesAndNewlines)
        isHidden=value?.isEmpty ?? true
        if let value,!value.isEmpty,text.stringValue != value {
            text.stringValue=value
            NSAccessibility.post(element:text,notification:.announcementRequested,userInfo:[.announcement:value,.priority:NSAccessibilityPriorityLevel.high.rawValue])
        }
    }
    @objc private func dismiss(){isHidden=true}
}

// MARK: - Window

private enum HomePage:Equatable {case pointer,settings}

// A key window where bare Esc goes to the page unless a field is being edited.
final class HomeWindow:NSWindow {
    var onEscape:(()->Void)?
    override func sendEvent(_ event:NSEvent) {
        if event.type == .keyDown,!event.isARepeat,
           event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            let editing=firstResponder is NSTextView || firstResponder is NSTextField
            if event.keyCode==53,!editing,let onEscape{onEscape();return}
        }
        super.sendEvent(event)
    }
}

final class AirPalmHome:NSObject,NSWindowDelegate {
    private static let initialSize=NSSize(width:440,height:540)
    let window:HomeWindow
    var onControl:(()->Void)?
    var onRecenter:(()->Void)?
    var onLearnGrip:(()->Void)?
    var onDisconnect:(()->Void)?
    var onSetup:(()->Void)?
    var onTeachTap:(()->Void)?
    var onSettings:(()->Void)?
    var onPointerSettingsChange:((PointerSettingsState)->Void)?
    var onClose:(()->Void)?

    fileprivate var phase=HomeControlPhase.needsInputs
    fileprivate var inputsReady=false
    fileprivate var pointerSettings=PointerSettingsState()

    let pad:AimPadView
    private let pageHost=NSView()
    private let notice=NoticeBar()
    private lazy var pointerPage=PointerPage(home:self)
    private lazy var settingsPage=SettingsPage(home:self)
    fileprivate private(set) var page=HomePage.pointer
    private var controlKey:HomeControlKey?

    init(pad:AimPadView=AimPadView()) {
        self.pad=pad;pad.setAccessibilityElement(true);pad.setAccessibilityRole(.image)
        window=HomeWindow(contentRect:NSRect(origin:.zero,size:Self.initialSize),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        super.init()
        window.title="AirPalm";window.titleVisibility = .hidden
        window.isReleasedWhenClosed=false;window.delegate=self
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.titlebarAppearsTransparent=true;window.titlebarSeparatorStyle = .none
        window.backgroundColor=HomePalette.canvas
        window.contentMinSize=NSSize(width:400,height:520);window.contentMaxSize=NSSize(width:560,height:4000)
        let toolbar=NSToolbar(identifier:"AirPalmRemote")
        toolbar.delegate=self;toolbar.displayMode = .iconOnly;toolbar.allowsUserCustomization=false
        if #available(macOS 15,*){toolbar.allowsDisplayModeCustomization=false}
        window.toolbar=toolbar;window.toolbarStyle = .unified
        let root=RemoteSurface(HomePalette.canvas)
        let stack=rkVStack([notice,pageHost],spacing:0,align:.leading)
        pageHost.translatesAutoresizingMaskIntoConstraints=false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo:root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo:root.bottomAnchor),
            notice.widthAnchor.constraint(equalTo:stack.widthAnchor),
            pageHost.widthAnchor.constraint(equalTo:stack.widthAnchor),
        ])
        window.contentView=root
        window.setContentSize(Self.initialSize)
        window.center()
        window.onEscape={[weak self] in self?.handleEscape()}
        present(.pointer)
    }

    // MARK: Public API

    func show() {
        if window.isMiniaturized{window.deminiaturize(nil)}
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    // Called about 12 times a second: returns early unless something visible changed.
    func updateControl(phase:HomeControlPhase,inputsReady:Bool) {
        let key=HomeControlKey(phase:phase,inputs:inputsReady)
        guard key != controlKey else{return}
        let announce=controlKey != nil && phase != self.phase
        controlKey=key
        self.phase=phase;self.inputsReady=inputsReady
        pointerPage.render()
        if announce{NSAccessibility.post(element:window,notification:.announcementRequested,userInfo:[.announcement:hmHero(phase).0,.priority:NSAccessibilityPriorityLevel.high.rawValue])}
    }

    func updateHold(_ progress:CGFloat?){pointerPage.updateHold(progress)}
    func setNotice(_ text:String?){notice.set(text)}
    func selectPointer(){present(.pointer)}
    func selectSettings() {
        guard page != .settings else{return}
        present(.settings)
        NSAccessibility.post(element:window,notification:.announcementRequested,userInfo:[.announcement:"设置",.priority:NSAccessibilityPriorityLevel.medium.rawValue])
    }
    func updatePointerSettings(_ value:PointerSettingsState) {
        guard value != pointerSettings else{return}
        pointerSettings=value;settingsPage.apply();pointerPage.render()
    }

    // MARK: Shared with pages

    fileprivate func changePointerSettings(_ value:PointerSettingsState) {
        pointerSettings=value;settingsPage.apply();pointerPage.render();onPointerSettingsChange?(value)
    }

    fileprivate func present(_ next:HomePage) {
        if next != page {
            if let responder=window.firstResponder as? NSView,responder.isDescendant(of:pageHost){_ = window.makeFirstResponder(nil)}
        }
        page=next
        let view:NSView
        switch next {
        case .pointer:pointerPage.render();view=pointerPage.view
        case .settings:settingsPage.apply();view=settingsPage.view
        }
        guard pageHost.subviews.first !== view else{return}
        pageHost.subviews.forEach{$0.removeFromSuperview()}
        rkPin(view,in:pageHost)
    }

    // MARK: Actions and keys

    @objc fileprivate func openSettings(){onSettings?()}

    private func handleEscape() {
        switch phase {
        case .closedCase(.openLid):onDisconnect?();return
        case .running,.connecting,.closedCase(.turnUpright),.closedCase(.holdStill):onControl?();return
        default:break
        }
        if page == .settings{present(.pointer)}
    }

    func windowShouldClose(_ sender:NSWindow)->Bool {
        sender.orderOut(nil)
        onClose?()
        return false
    }
}

private extension NSToolbarItem.Identifier {
    static let homeSettings=NSToolbarItem.Identifier("AirPalmSettings")
}

extension AirPalmHome:NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{[.flexibleSpace,.homeSettings]}
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier]{toolbarDefaultItemIdentifiers(toolbar)}
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier identifier:NSToolbarItem.Identifier,willBeInsertedIntoToolbar flag:Bool)->NSToolbarItem? {
        let item=NSToolbarItem(itemIdentifier:identifier)
        if identifier == .homeSettings {
            item.image=rkSymbol("gearshape",15);item.label="设置";item.toolTip="设置（⌘,）"
            item.isBordered=true;item.target=self;item.action=#selector(openSettings)
        } else{return nil}
        return item
    }
}

// MARK: - Pointer

private final class PointerPage:NSObject {
    unowned let home:AirPalmHome
    let view:NSScrollView
    private let stage=RemoteSurface(HomePalette.stage,radius:18)
    private let art=CaseStepView()
    private let chip=StatusChip()
    private let title=rkTitle("",26,align:.center)
    private let subtitle=rkWrap("",13,align:.center)
    private let primary=RemoteButton("开始控制光标",height:48)
    private let recenter=RemoteButton("重新居中",style:.tertiary,symbol:"scope",height:32)
    private let recalibrate=RemoteButton("重新校准…",style:.tertiary,symbol:"dot.viewfinder",height:32)
    private let disconnect=RemoteButton("断开连接",style:.tertiary,symbol:"xmark.circle",height:32)
    private let secondary=NSStackView()
    private var showingPad:Bool?

    init(home:AirPalmHome) {
        self.home=home
        let page=hmScrollPage(top:4);view=page.0
        super.init()
        let column=page.1
        stage.translatesAutoresizingMaskIntoConstraints=false
        stage.heightAnchor.constraint(equalToConstant:228).isActive=true
        art.fill=0.86
        for view in [art,home.pad] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints=false;stage.addSubview(view)
        }
        NSLayoutConstraint.activate([
            art.topAnchor.constraint(equalTo:stage.topAnchor,constant:8),art.bottomAnchor.constraint(equalTo:stage.bottomAnchor,constant:-8),
            art.leadingAnchor.constraint(equalTo:stage.leadingAnchor),art.trailingAnchor.constraint(equalTo:stage.trailingAnchor),
            home.pad.centerXAnchor.constraint(equalTo:stage.centerXAnchor),home.pad.centerYAnchor.constraint(equalTo:stage.centerYAnchor),
            home.pad.heightAnchor.constraint(equalTo:stage.heightAnchor,constant:-32),
            home.pad.widthAnchor.constraint(equalTo:home.pad.heightAnchor,multiplier:1.6),
        ])
        column.addFull(stage);column.gap(18)
        column.addCentered(chip);column.gap(12)
        column.addFull(title);column.gap(6)
        column.addFull(subtitle);column.gap(22)
        primary.target=self;primary.action=#selector(primaryPressed)
        column.addFull(primary);column.gap(8)
        recenter.target=self;recenter.action=#selector(recenterPressed)
        recalibrate.target=self;recalibrate.action=#selector(recalibratePressed)
        disconnect.target=self;disconnect.action=#selector(disconnectPressed)
        recenter.toolTip="以当前瞄准方向作为中心";recalibrate.toolTip="对准三个校准点，让 AirPalm 识别屏幕范围"
        disconnect.toolTip="结束会话。再次使用时，点击连接后打开盒盖。"
        secondary.orientation = .horizontal;secondary.spacing=4
        secondary.addArrangedSubview(recenter);secondary.addArrangedSubview(recalibrate);secondary.addArrangedSubview(disconnect)
        column.addCentered(secondary)
        render()
    }

    func render() {
        let phase=home.phase
        let hero=hmHero(phase),command=hmCommand(phase)
        rkSetText(title,hero.0);rkSetText(subtitle,hero.1)
        if primary.title != command.title{primary.title=command.title}
        if primary.hint != command.hint{primary.hint=command.hint}
        // The hint names the key: Return confirms the closed lid, esc cancels.
        let key=command.hint=="Return" ? "\r":command.hint=="esc" ? "\u{1b}":""
        if primary.keyEquivalent != key{primary.keyEquivalent=key}
        // Until the closed case is upright and held, the stage shows the step to do with it.
        let connected:Bool
        switch phase {
        // Closed before Connect and while asking for Accessibility, the lid opening while Connect waits, then the open case.
        case .needsInputs:connected=false;art.step = .closed
        case .closedCase(.openLid):connected=false;art.step = .opening
        case .connecting:connected=false;art.step = .open
        case .closedCase(.closeLid):connected=false;art.step = .close
        case .closedCase(.turnUpright):connected=false;art.step = .turn
        case .closedCase(.holdStill):connected=false;art.step = .closed
        case .needsAccessibility:connected=home.inputsReady;art.step = .closed
        default:connected=true
        }
        let live:Bool
        switch phase {
        case .needsInputs:chip.set("未连接",dot:false);live=false
        case .connecting:chip.set("正在连接…",dot:false);live=false
        case .closedCase(.openLid):chip.set("正在等待开盖",dot:false);live=false
        case .needsAccessibility:chip.set(connected ? "已连接":"未连接",dot:connected);live=false
        case .ready:chip.set("已连接");live=false
        case .running:chip.set("正在控制光标",live:true);live=true
        case .paused:chip.set("已暂停");live=false
        case .closedCase(.closeLid):chip.set("已连接");live=false
        case .closedCase(.turnUpright):chip.set("已连接");live=false
        case .closedCase(.holdStill):chip.set("保持静止",dot:false);live=false
        case .closedCase(.calibrate):chip.set("正在校准",dot:false);live=false
        case .closedCase(.recenter):chip.set("正在重新居中",dot:false);live=false
        }
        if showingPad != connected {
            showingPad=connected
            home.pad.isHidden = !connected;art.isHidden=connected
        }
        home.pad.live=live;home.pad.setAccessibilityLabel(live ? "实时光标预览":"光标预览")
        let screens=home.pointerSettings.screens
        home.pad.caption=screens.indices.contains(home.pointerSettings.screen) && screens.count>1 ? screens[home.pointerSettings.screen]:""
        // Centered rows live in holders; hiding the holder collapses the row.
        // The closed case stays connected through Pause until Disconnect.
        switch phase {
        case .running,.paused:recenter.isHidden=false;recalibrate.isHidden=false;disconnect.isHidden=false;secondary.superview?.isHidden=false
        case .ready:recenter.isHidden=true;recalibrate.isHidden=false;disconnect.isHidden=false;secondary.superview?.isHidden=false
        case .closedCase(.calibrate):recenter.isHidden=true;recalibrate.isHidden=true;disconnect.isHidden=false;secondary.superview?.isHidden=false
        // Saved edges might not suit a new grip, so all three dots stay one click away.
        case .closedCase(.recenter):recenter.isHidden=true;recalibrate.isHidden=false;disconnect.isHidden=false;secondary.superview?.isHidden=false
        default:secondary.superview?.isHidden=true
        }
    }

    func updateHold(_ progress:CGFloat?){art.holdProgress=progress}
    @objc private func primaryPressed(){home.onControl?()}
    @objc private func recenterPressed(){home.onRecenter?()}
    @objc private func recalibratePressed(){home.onLearnGrip?()}
    @objc private func disconnectPressed(){home.onDisconnect?()}
}

// MARK: - Settings

private final class SettingsPage:NSObject {
    unowned let home:AirPalmHome
    let view:NSScrollView
    private let screens=NSPopUpButton()
    private let pairs=NSPopUpButton()
    private let speed=NSSlider(value:1,minValue:0.4,maxValue:2.4,target:nil,action:nil)
    private let clickSound=InkSwitch()
    private let shortcutControl=PointerShortcutControl()
    private let speedValue=rkLabel("1.0×",13,.medium)
    // Smoothing, taps and scroll settings are applied as soon as the preferences change.
    private let steadiness=NSSlider(value:0.5,minValue:0,maxValue:1,target:nil,action:nil)
    private let snappiness=NSSlider(value:14,minValue:0,maxValue:40,target:nil,action:nil)
    private let glide=NSSlider(value:0.03,minValue:0,maxValue:0.1,target:nil,action:nil)
    private let backTap=InkSwitch(),twistScroll=InkSwitch(),openAtLogin=InkSwitch()
    private let scrollDirection=NSPopUpButton()
    private let loginNote=rkLabel("登录 Mac 时在菜单栏启动 AirPalm。",12,.regular,.secondaryLabelColor)
    private func applyLogin(){
        openAtLogin.setOn(LoginItem.isEnabled || LoginItem.needsApproval,animated:false)
        rkSetText(loginNote,LoginItem.needsApproval ? "请在「系统设置 → 通用 → 登录项」中允许 AirPalm。":"登录 Mac 时在菜单栏启动 AirPalm。")
    }
    private let scrollSpeed=NSSlider(value:1,minValue:0.3,maxValue:3,target:nil,action:nil)
    private let frontFirmness=NSSlider(value:ClosedCaseTapDetector.frontTapDefault,
        minValue:ClosedCaseTapDetector.frontTapRange.lowerBound,maxValue:ClosedCaseTapDetector.frontTapRange.upperBound,target:nil,action:nil)
    private let frontFirmnessValue=rkLabel("",13,.medium)
    private let backFirmness=NSSlider(value:0.25,minValue:0.15,maxValue:0.8,target:nil,action:nil)
    private let backFirmnessValue=rkLabel("",13,.medium)
    private let steadinessValue=rkLabel("",13,.medium),snappinessValue=rkLabel("",13,.medium),glideValue=rkLabel("",13,.medium),scrollSpeedValue=rkLabel("",13,.medium)
    // Steadiness 0…1 maps to the filter's resting cutoff 3.5 Hz…0.4 Hz on a log scale (default 1.2 Hz ≈ 0.49).
    private static func cutoff(_ v:Double)->Double{3.5*pow(0.4/3.5,v)}
    private static func steadinessFor(_ cutoff:Double)->Double{log(cutoff/3.5)/log(0.4/3.5)}
    private func sliderRow(_ slider:NSSlider,_ label:String,_ left:String,_ right:String,_ value:NSTextField)->NSView{
        slider.target=self;slider.action=#selector(extrasChanged(_:));slider.isContinuous=true;slider.setAccessibilityLabel(label)
        value.font = .monospacedDigitSystemFont(ofSize:13,weight:.medium);value.setContentHuggingPriority(.required,for:.horizontal)
        let ends=hmRow([rkLabel(left,12,.regular,.secondaryLabelColor)],trailing:[rkLabel(right,12,.regular,.secondaryLabelColor)])
        let track=rkVStack([rkLabel(label,13,.medium),slider,ends],spacing:2,align:.leading)
        ends.widthAnchor.constraint(equalTo:slider.widthAnchor).isActive=true
        slider.widthAnchor.constraint(equalTo:track.widthAnchor).isActive=true
        track.setHuggingPriority(.init(1),for:.horizontal)
        let row=rkHStack([track,value],spacing:14);row.alignment = .centerY
        return row
    }

    init(home:AirPalmHome) {
        self.home=home
        let page=hmScrollPage(top:2);view=page.0
        super.init()
        let column=page.1
        // With no section tabs, this is the way back besides esc and ⌘1.
        let back=RemoteButton("光标",style:.tertiary,symbol:"chevron.left",height:28,target:self,action:#selector(backPressed))
        back.setAccessibilityLabel("返回光标页")
        column.addFull(hmRow([back]));column.gap(4)
        column.addFull(rkLabel("设置",22,.bold))
        column.addHeader("通用")
        openAtLogin.setAccessibilityLabel("登录时打开")
        openAtLogin.onChange={[weak self] on in LoginItem.set(on);UserDefaults.standard.set(true,forKey:LoginItem.askedKey);self?.applyLogin()}
        column.addFull(hmSettingRow("登录时打开",detail:loginNote,openAtLogin))
        column.addHeader("AirPods")
        pairs.target=self;pairs.action=#selector(changed(_:));pairs.setAccessibilityLabel("要连接的 AirPods")
        column.addFull(hmSettingRow("连接设备",nil,pairs))
        column.addHeader("屏幕")
        screens.target=self;screens.action=#selector(changed(_:));screens.setAccessibilityLabel("要控制的屏幕")
        column.addFull(hmSettingRow("目标屏幕",nil,screens))
        column.addHeader("光标速度")
        speed.target=self;speed.action=#selector(changed(_:));speed.isContinuous=true;speed.setAccessibilityLabel("光标速度")
        speedValue.font = .monospacedDigitSystemFont(ofSize:13,weight:.medium)
        speedValue.setContentHuggingPriority(.required,for:.horizontal)
        let ends=hmRow([rkLabel("更慢",12,.regular,.secondaryLabelColor)],trailing:[rkLabel("更快",12,.regular,.secondaryLabelColor)])
        let track=rkVStack([speed,ends],spacing:2,align:.leading)
        ends.widthAnchor.constraint(equalTo:speed.widthAnchor).isActive=true
        speed.widthAnchor.constraint(equalTo:track.widthAnchor).isActive=true
        track.setHuggingPriority(.init(1),for:.horizontal)
        let slider=rkHStack([track,speedValue],spacing:14);slider.alignment = .top
        column.addFull(slider)
        column.addHeader("平滑度")
        column.addFull(sliderRow(steadiness,"静止时的稳定性","响应更快","更加稳定",steadinessValue))
        column.addFull(sliderRow(snappiness,"快速移动时的响应","更平滑","更灵敏",snappinessValue))
        column.addFull(sliderRow(glide,"滑行缓冲","关闭","更柔和",glideValue))
        let resetSmooth=RemoteButton("恢复默认",style:.secondary,height:28,target:self,action:#selector(resetSmoothing))
        column.addFull(hmSettingRow("默认平滑度","静止稳定性 1.2 Hz，快速移动响应 14，滑行缓冲 30 毫秒。",resetSmooth))
        column.addHeader("右键")
        backTap.setAccessibilityLabel("敲击盒背面触发右键");backTap.onChange={[weak self] _ in self?.extrasChanged(nil)}
        column.addFull(hmSettingRow("敲击盒背面","按住 Control 并轻敲盒正面一下，也能右键点按。",backTap))
        column.addFull(sliderRow(backFirmness,"背面敲击力度","轻敲即可","忽略握姿变化",backFirmnessValue))
        column.addHeader("滚动")
        twistScroll.setAccessibilityLabel("扭转滚动");twistScroll.onChange={[weak self] _ in self?.extrasChanged(nil)}
        column.addFull(hmSettingRow("扭转滚动","像拧钥匙一样转动盒子超过约 15°。滚动时光标保持静止。",twistScroll))
        column.addFull(sliderRow(scrollSpeed,"滚动速度","更慢","更快",scrollSpeedValue))
        scrollDirection.addItems(withTitles:["标准","反向"])
        scrollDirection.target=self;scrollDirection.action=#selector(extrasChanged(_:));scrollDirection.setAccessibilityLabel("滚动方向")
        column.addFull(hmSettingRow("滚动方向","选择反向可交换上、下滚动对应的扭转方向。",scrollDirection))
        column.addHeader("左键单击")
        column.addFull(sliderRow(frontFirmness,"正面敲击力度","轻敲即可","需要较重敲击",frontFirmnessValue))
        clickSound.setAccessibilityLabel("点击提示音");clickSound.onChange={[weak self] _ in self?.changed(nil)}
        column.addFull(hmSettingRow("点击提示音","识别成功并点击时，由 Mac 播放提示音。",clickSound))
        let teachTap=RemoteButton("训练双敲…",style:.secondary,height:32,target:self,action:#selector(teachTap))
        column.addFull(hmSettingRow("正面双敲","正面连续轻敲两下会左键单击一次。练习时，每两下算一组。",teachTap))
        column.addHeader("校准")
        let recalibrate=RemoteButton("重新校准…",style:.secondary,height:32,target:self,action:#selector(recalibrate))
        column.addFull(hmSettingRow("屏幕校准","依次对准三个校准点，让 AirPalm 识别屏幕范围。",recalibrate))
        column.addHeader("快捷键")
        column.addFull(hmSettingRow("启动或暂停光标控制",detail:shortcutControl.note,shortcutControl))
        column.addFull(RemoteRule())
        let setup=RemoteButton("重新运行设置向导…",style:.secondary,height:32,target:self,action:#selector(setup))
        column.addFull(hmSettingRow("设置向导","重新设置权限、连接耳机和校准光标。",setup))
        apply()
    }

    func apply() {
        let state=home.pointerSettings
        if screens.itemTitles != state.screens{screens.removeAllItems();screens.addItems(withTitles:state.screens)}
        if screens.itemArray.indices.contains(state.screen){screens.selectItem(at:state.screen)}
        screens.isEnabled=state.screens.count>1
        let pairTitles=state.pairs.isEmpty ? ["未找到支持的 AirPods"]:state.pair<0 ? ["选择你的 AirPods"]+state.pairs:state.pairs
        if pairs.itemTitles != pairTitles{pairs.removeAllItems();pairs.addItems(withTitles:pairTitles)}
        pairs.selectItem(at:max(0,state.pair));pairs.isEnabled=state.pairs.count>1
        speed.doubleValue=state.speed
        rkSetText(speedValue,String(format:"%.1f×",state.speed))
        speed.setAccessibilityValueDescription(String(format:"默认速度的 %.1f 倍",state.speed))
        clickSound.setOn(state.clickSound,animated:false)
        applyExtras();applyLogin()
    }
    private func applyExtras(){
        let minCutoff=ClosedCasePointerFilter.tuning("smoothingMinCutoff",1.2,0.4...3.5)
        let beta=ClosedCasePointerFilter.tuning("smoothingBeta",14,0...40),tau=ClosedCasePointerFilter.tuning("glideTime",0.03,0...0.1)
        steadiness.doubleValue=Self.steadinessFor(minCutoff);snappiness.doubleValue=beta;glide.doubleValue=tau
        rkSetText(steadinessValue,String(format:"%.1f Hz",minCutoff));rkSetText(snappinessValue,String(format:"%.0f",beta))
        rkSetText(glideValue,tau<0.002 ? "关闭":String(format:"%.0f 毫秒",tau*1000))
        backTap.setOn(PointerExtras.backTapRightClick,animated:false);twistScroll.setOn(PointerExtras.twistScroll,animated:false)
        scrollDirection.selectItem(at:PointerExtras.scrollReverse ? 1:0)
        scrollSpeed.doubleValue=PointerExtras.scrollSpeed;rkSetText(scrollSpeedValue,String(format:"%.1f×",PointerExtras.scrollSpeed))
        frontFirmness.doubleValue=PointerExtras.frontTapFirmness;rkSetText(frontFirmnessValue,String(format:"%.2f g",PointerExtras.frontTapFirmness))
        backFirmness.doubleValue=PointerExtras.backTapFirmness;rkSetText(backFirmnessValue,String(format:"%.2f g",PointerExtras.backTapFirmness));backFirmness.isEnabled=backTap.isOn
        scrollSpeed.isEnabled=twistScroll.isOn;scrollDirection.isEnabled=twistScroll.isOn
    }
    @objc private func extrasChanged(_ sender:Any?){
        let d=UserDefaults.standard
        d.set((Self.cutoff(steadiness.doubleValue)*10).rounded()/10,forKey:"smoothingMinCutoff")
        d.set(snappiness.doubleValue.rounded(),forKey:"smoothingBeta")
        d.set(glide.doubleValue<0.002 ? 0:(glide.doubleValue*1000).rounded()/1000,forKey:"glideTime")
        d.set(backTap.isOn,forKey:"backTapRightClick");d.set(twistScroll.isOn,forKey:"twistScroll");d.set(scrollDirection.indexOfSelectedItem==1,forKey:"scrollReverse")
        d.set((scrollSpeed.doubleValue*10).rounded()/10,forKey:"scrollSpeed")
        d.set((frontFirmness.doubleValue*100).rounded()/100,forKey:"frontTapFirmness")
        d.set((backFirmness.doubleValue*100).rounded()/100,forKey:"backTapFirmness")
        applyExtras()
    }
    @objc private func resetSmoothing(){PointerExtras.resetSmoothing();applyExtras()}
    @objc private func changed(_ sender:Any?) {
        var value=home.pointerSettings
        value.screen=max(0,screens.indexOfSelectedItem);value.speed=(speed.doubleValue*10).rounded()/10;value.clickSound=clickSound.isOn
        if !value.pairs.isEmpty{value.pair=pairs.indexOfSelectedItem-(value.pair<0 ? 1:0)}
        home.changePointerSettings(value)
    }
    @objc private func backPressed(){home.present(.pointer)}
    @objc private func recalibrate(){home.onLearnGrip?()}
    @objc private func setup(){home.onSetup?()}
    @objc private func teachTap(){home.onTeachTap?()}
}
