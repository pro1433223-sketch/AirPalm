import AppKit

// First run: from "just installed" to "pointing" in four steps. Every view is
// built once; update() arrives ~12×/s and only diffs what is on screen.

// How far the closed case is through connecting: lid open, lid closed, upright.
enum SetupLink:Equatable {case idle,openLid,connecting,closeLid,turnUpright,holdStill,connected}

// How far setup is through learning this person's tap.
struct SetupTaps:Equatable {
    enum Feedback {case soft,unsteady,noisy,gradual,secondMissing}
    var heard=0
    var mixed=false,listening=false,learned=false,failed=false
    var feedback:Feedback?
    var total=0
    var waitingForSecond=false
    var cadence:Double?
}

struct SetupState:Equatable {
    var link=SetupLink.idle
    var problem:String?=nil          // why the last connection ended, in the user's words
    var accessibilityTrusted=false
    var calibrating=false
    var calibrated=false
    var holdProgress=0.0
    var motionStalled=false
    var tapFirmness=ClosedCaseTapDetector.frontTapDefault
    var taps=SetupTaps()
    var connected:Bool{link == .connected}
    var canLearnTap:Bool{connected && !motionStalled}
}

final class SetupAssistant:NSObject,NSWindowDelegate {
    let window:NSWindow
    var onConnect,onChooseAirPods,onLidOpen,onLidClosed,onRequestAccessibility,onCalibrate,onLearnTap,onStopLearningTap,onFinish,onClose:(()->Void)?
    private(set) var step=0
    private(set) var completed=false

    private enum Action{case none,connect,chooseAirPods,lidOpen,lidClosed,openAccessibility,calibrate,learnTap,reconnect,next,finish}
    private static let copy=[
        ("允许 AirPalm 控制光标","点击「允许」打开「辅助功能」，将 AirPalm 拖入列表并启用，即可控制光标和点击。"),
        ("连接你的 AirPods","两只耳机都放在盒内。先合盖，点击「连接」后再开盖。"),
        ("校准屏幕位置","用平时的握姿依次对准屏幕中央、右边缘和上边缘，在每个点停稳片刻即可自动记录。"),
        ("训练双敲","在盒正面按平时的节奏敲两下。两下算一个点，练三组。"),
    ]
    private static let connectEffects="会话期间，Mac 音频会切出 AirPods。请在通话结束后连接。结束会话可能消耗盒内暂存的诊断数据，并留下部分连接设置的变化。"
    private var state=SetupState()
    private var everConnected=false
    private var finishAfterAuthorization=false
    private var helpDue=false
    private var helpTimer:Timer?
    private var primaryAction=Action.none
    private var secondaryAction=Action.none
    private var waiting:Timer?
    // Long enough to see a step's check mark, and to read the step before the dots cover it.
    private static let beat=0.8,readFor=1.5

    private let steps=SetupSteps()
    private let page=NSView()
    private let titleLabel=rkTitle("",26,align:.center)
    private let bodyLabel=rkWrap("",14,align:.center)
    private let stage=RemoteSurface(HomePalette.stage,radius:16)
    private let caseArt=CaseStepView()
    private let access=SetupAccessArt()
    private let targets=SetupTargetArt()
    private let tapArt=SetupTapArt()
    private let chip=StatusChip()
    private let check=SetupCheck()
    private let note=rkWrap("",13,align:.center)
    private let footer=rkHStack([],spacing:6),footerKey=KeyCap(PointerShortcut.current.label)
    private let back=RemoteButton("返回",style:.tertiary,height:36)
    private let secondary=RemoteButton("",style:.secondary)
    private let primary=RemoteButton("",style:.primary,hint:"Return")

    override init() {
        window=SetupWindow(contentRect:NSRect(x:0,y:0,width:560,height:620),styleMask:[.titled,.closable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        super.init()
        window.title="设置 AirPalm";window.titleVisibility = .hidden
        window.titlebarAppearsTransparent=true;window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed=false;window.backgroundColor=HomePalette.canvas;window.delegate=self
        window.collectionBehavior.insert(.moveToActiveSpace)
        build();apply();window.center()
    }

    // Opens at the first incomplete step; an open window keeps its place.
    func show(at step:Int?=nil) {
        let next=step ?? (!window.isVisible && !window.isMiniaturized ? firstIncomplete:nil)
        if window.isMiniaturized{window.deminiaturize(nil)}
        if !window.isVisible{window.center()}
        window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
        if let next{go(to:next)}
    }

    func go(to step:Int) {
        let next=min(Self.copy.count-1,max(0,step)),changed=next != self.step
        waiting?.invalidate();waiting=nil
        if self.step==3,next != 3{onStopLearningTap?()}
        self.step=next
        // The case is already in hand, so this step just starts listening.
        if next==3,state.canLearnTap,!state.taps.learned,!state.taps.failed,!state.taps.listening{onLearnTap?()}
        apply()
        guard changed else{return}
        if let responder=window.firstResponder as? NSView,responder.isHiddenOrHasHiddenAncestor{window.makeFirstResponder(nil)}
        reveal(page);announce("第 \(next+1) 步，共 \(Self.copy.count) 步。\(next==1 ? linkCopy(state.link).0:Self.copy[next].0)")
    }

    func update(_ next:SetupState) {
        guard next != state else{return}
        let old=state,wasConnected=everConnected
        state=next;apply()
        // A link that drops on the tap step takes the listening with it; one that comes back picks it up.
        if step==3{
            if old.connected && !next.connected{onStopLearningTap?()}
            else if !old.canLearnTap,next.canLearnTap,!next.taps.learned,!next.taps.failed,!next.taps.listening{onLearnTap?()}
        }
        guard window.isVisible else{return}
        if step==1,old.link != next.link {
            reveal(caseArt)
            if next.connected && !wasConnected{announce("已连接")}else if next.link != .idle{announce(linkCopy(next.link).0)}
        }
        if step==0,next.accessibilityTrusted,!old.accessibilityTrusted{announce("已授权")}
        if step==2,next.calibrated,!next.calibrating,old.calibrating || !old.calibrated{announce("已校准")}
        if step==3,next.taps.learned,!old.taps.learned{announce("训练完成")}
        else if step==3,next.taps.heard != old.taps.heard,next.taps.heard>0{announce("已识别 \(next.taps.heard)/\(ClosedCaseTapLearner.taps) 组")}
        if let following=Self.following(step,from:old,to:next){
            // Accessibility is granted over in System Settings, so setup comes back to the front.
            if step==0{window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
            after(Self.beat){[weak self] in
                guard let self else{return}
                if self.finishAfterAuthorization && self.step==0{self.perform(.finish)}
                else{self.lead(to:following)}
            }
        }
    }

    // Once a step is done it leads to the next by itself: with the case in hand, the mouse is out of reach.
    static func following(_ step:Int,from old:SetupState,to next:SetupState)->Int? {
        switch step {
        case 0:return next.accessibilityTrusted && !old.accessibilityTrusted ? 1:nil
        case 1:return next.connected && !old.connected ? (next.calibrated ? 3:2):nil
        case 2:return next.calibrated && !next.calibrating && (old.calibrating || !old.calibrated) ? 3:nil
        default:return nil
        }
    }
    private func lead(to next:Int) {
        go(to:next)
        guard next==2 else{return}
        after(Self.readFor){[weak self] in
            guard let self,self.step==2,self.state.connected,!self.state.calibrated,!self.state.calibrating else{return}
            self.onCalibrate?()
        }
    }
    private func after(_ delay:TimeInterval,_ action:@escaping()->Void) {
        waiting?.invalidate()
        waiting=Timer.scheduledTimer(withTimeInterval:delay,repeats:false){[weak self] _ in self?.waiting=nil;action()}
    }

    func windowWillClose(_ notification:Notification) {
        helpTimer?.invalidate();helpTimer=nil;helpDue=false
        waiting?.invalidate();waiting=nil
        onClose?()
    }

    private var firstIncomplete:Int {
        if !state.accessibilityTrusted{return 0}
        if !state.connected{return 1}
        return state.calibrated ? 3:2
    }

    private func build() {
        let root=NSView(),rule=RemoteRule()
        window.contentView=root
        for view in [steps,page,rule,back,secondary,primary] as [NSView]{view.translatesAutoresizingMaskIntoConstraints=false;root.addSubview(view)}
        let lead=rkLabel("AirPalm 位于菜单栏。按",13,.regular,.secondaryLabelColor)
        let tail=rkLabel("可在任意应用暂停。",13,.regular,.secondaryLabelColor)
        for view in [lead,footerKey,tail]{view.setAccessibilityElement(false);footer.addArrangedSubview(view)}
        footer.setAccessibilityElement(true);footer.setAccessibilityRole(.staticText)
        let status=rkVStack([chip,check,note,footer],spacing:12,align:.centerX)
        for view in [titleLabel,bodyLabel,stage,status] as [NSView]{view.translatesAutoresizingMaskIntoConstraints=false;page.addSubview(view)}
        stage.addSubview(caseArt)
        rkPin(access,in:stage);rkPin(targets,in:stage);rkPin(tapArt,in:stage)
        caseArt.fill=0.86
        NSLayoutConstraint.activate([
            steps.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor,constant:8),
            steps.centerXAnchor.constraint(equalTo:root.centerXAnchor),
            page.topAnchor.constraint(equalTo:steps.bottomAnchor),
            page.leadingAnchor.constraint(equalTo:root.leadingAnchor),
            page.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            page.bottomAnchor.constraint(equalTo:rule.topAnchor),
            titleLabel.topAnchor.constraint(equalTo:page.topAnchor,constant:28),
            titleLabel.leadingAnchor.constraint(equalTo:page.leadingAnchor,constant:48),
            titleLabel.trailingAnchor.constraint(equalTo:page.trailingAnchor,constant:-48),
            bodyLabel.topAnchor.constraint(equalTo:titleLabel.bottomAnchor,constant:8),
            bodyLabel.leadingAnchor.constraint(equalTo:titleLabel.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo:titleLabel.trailingAnchor),
            stage.topAnchor.constraint(equalTo:page.topAnchor,constant:136),
            stage.centerXAnchor.constraint(equalTo:page.centerXAnchor),
            stage.widthAnchor.constraint(equalToConstant:464),
            stage.heightAnchor.constraint(equalToConstant:220),
            caseArt.centerXAnchor.constraint(equalTo:stage.centerXAnchor),
            caseArt.centerYAnchor.constraint(equalTo:stage.centerYAnchor),
            caseArt.widthAnchor.constraint(equalTo:stage.widthAnchor),
            caseArt.heightAnchor.constraint(equalToConstant:204),
            status.topAnchor.constraint(equalTo:stage.bottomAnchor,constant:20),
            status.centerXAnchor.constraint(equalTo:page.centerXAnchor),
            note.widthAnchor.constraint(equalToConstant:464),
            rule.leadingAnchor.constraint(equalTo:root.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-64),
            back.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:16),
            back.centerYAnchor.constraint(equalTo:root.bottomAnchor,constant:-32),
            primary.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-20),
            primary.centerYAnchor.constraint(equalTo:back.centerYAnchor),
            secondary.trailingAnchor.constraint(equalTo:primary.leadingAnchor,constant:-8),
            secondary.centerYAnchor.constraint(equalTo:back.centerYAnchor),
        ])
        back.target=self;back.action=#selector(backPressed)
        secondary.target=self;secondary.action=#selector(secondaryPressed)
        primary.target=self;primary.action=#selector(primaryPressed);primary.keyEquivalent="\r"
    }

    private func apply() {
        let s=state
        if s.connected{everConnected=true}
        // The help line waits for six quiet seconds of looking for the AirPods.
        if step != 1 || s.link != .connecting{helpTimer?.invalidate();helpTimer=nil;helpDue=false}
        else if helpTimer==nil,!helpDue{helpTimer=Timer.scheduledTimer(withTimeInterval:6,repeats:false){[weak self] _ in self?.helpTimer=nil;self?.helpDue=true;self?.apply()}}
        steps.set(current:step,done:[s.accessibilityTrusted,everConnected,s.calibrated && !s.calibrating,s.taps.learned])
        var art:NSView=caseArt,chipText:String?,dot=false,checkText:String?,noteText:String?
        var main=("继续",Action.next),alt:(String,Action)?
        var copy=Self.copy[step]
        caseArt.holdProgress=nil
        switch step {
        case 0:
            art=access;access.on=s.accessibilityTrusted
            if s.accessibilityTrusted{checkText="已授权"}else{main=("允许",.openAccessibility);alt=("暂时跳过",.next)}
            if finishAfterAuthorization {
                noteText="连接和校准已完成。授予辅助功能权限后即可开始控制光标。"
                alt=nil
                if s.accessibilityTrusted{main=("完成",.finish)}
            }
        case 1:
            // Closed to start, the lid opening, close it, turn it upright: each sub-step brings its own words and art.
            copy=linkCopy(s.link)
            switch s.link {
            case .idle:
                caseArt.step = .closed;main=("连接",.connect);var problem=s.problem
                // Setup has no Settings to send them to, so the choice comes from here.
                if s.problem==ClosedCaseAirPods.Choice.several.failure{main=("选择 AirPods…",.chooseAirPods);problem="这台 Mac 已配对多副兼容的 AirPods。请选择要使用的那一副。"}
                // A problem doesn't replace the effects: the person hasn't connected yet.
                noteText=[problem,Self.connectEffects].compactMap{$0}.joined(separator:"\n\n")
            case .openLid:caseArt.step = .opening;chipText="正在等待开盖";main=("已开盖",.lidOpen)
            case .connecting:
                caseArt.step = .open;chipText="正在查找 AirPods…";main=("正在连接…",.none)
                if helpDue{noteText="连接不上时，请短暂取出一只耳机，再放回盒内。"}
            case .closeLid:caseArt.step = .close;chipText="已连接";dot=true;main=("已合盖",.lidClosed)
            case .turnUpright:caseArt.step = .turn;chipText="已连接";dot=true;main=("继续",.none)
            case .holdStill:caseArt.step = .closed;caseArt.holdProgress=CGFloat(s.holdProgress);chipText="保持静止";main=("继续",.none)
            case .connected:caseArt.step = .point;chipText="已连接";dot=true
            }
        case 2:
            art=targets;targets.done=s.calibrated && !s.calibrating
            if s.calibrating{main=("正在校准…",.none)}
            else if !s.connected{main=("重新连接",.reconnect);noteText=s.problem ?? "充电盒已断开。请重新连接，然后开盖。"}
            else if s.calibrated{checkText="已校准";alt=("重新校准",.calibrate)}
            else{main=("开始校准",.calibrate)}
        case 3:
            art=tapArt;tapArt.heard=s.taps.heard;tapArt.waiting=s.taps.waitingForSecond && !s.motionStalled
            copy.1 += String(format:"\n当前敲击力度 %.2f g",s.tapFirmness)
            if !s.connected{main=("重新连接",.reconnect);noteText=s.problem ?? "充电盒已断开。请重新连接，然后开盖。"}
            // Teaching the tap is the last step, so once it's done the primary finishes setup.
            else if s.taps.learned{
                checkText="训练完成";main=("完成",.finish);alt=("重新敲击",.learnTap)
                noteText=s.taps.cadence.map{String(format:"已记住你的敲击方向和约 %.2f 秒的间隔。",$0)}
                    ?? "控制光标时，正面轻敲两下会左键单击一次。"
            }
            else if s.taps.failed{main=("重试",.learnTap);alt=("暂时跳过",.finish);noteText="敲击方向不一致。请拿稳盒子，每次敲同一个位置。"}
            else{
                main=("暂时跳过",.finish)
                chipText="已识别 \(s.taps.heard)/\(ClosedCaseTapLearner.taps) 组"
                if s.motionStalled{noteText="正在等待充电盒的运动数据，恢复后可继续敲击。"}
                else if s.taps.waitingForSecond{noteText="收到第一下，等第二下。"}
                else if s.taps.mixed{noteText="收到 \(s.taps.total) 组，\(s.taps.heard) 组方向一致。请敲盒正面的同一位置。"}
                else{
                    switch s.taps.feedback{
                    case .soft:noteText="读到的震动低于当前力度。请用指尖短促地敲盒正面。"
                    case .unsteady:noteText="读到了冲击，请先拿稳盒子，再轻敲。"
                    case .noisy:noteText="冲击和前一刻的晃动接近。请停稳片刻再轻敲。"
                    case .gradual:noteText="读到了移动，请用指尖短促地敲一下。"
                    case .secondMissing:noteText="只收到一下。请在同一位置连续轻敲两下。"
                    case nil:noteText="可以先跳过，以后从「设置 → 训练双敲」重试。"
                    }
                }
            }
        default:break
        }
        rkSetText(titleLabel,copy.0);rkSetText(bodyLabel,copy.1);show(bodyLabel,!copy.1.isEmpty)
        for view in [caseArt,access,targets,tapArt] as [NSView]{show(view,view === art)}
        show(chip,chipText != nil);if let chipText{chip.set(chipText,dot:dot)}
        show(check,checkText != nil);if let checkText{check.text=checkText}
        show(note,noteText != nil);if let noteText{rkSetText(note,noteText)}
        show(footer,main.1 == .finish)
        if footerKey.text != PointerShortcut.current.label{footerKey.text=PointerShortcut.current.label}
        footer.setAccessibilityLabel("AirPalm 位于菜单栏。在任意应用按 \(PointerShortcut.current.spoken) 可暂停。")
        show(back,step>0);enable(back,!s.calibrating)
        // The Return chip only shows while Return can act.
        let live=main.1 != .none,hint=live ? "Return":nil
        primaryAction=main.1;retitle(primary,main.0);enable(primary,live);if primary.hint != hint{primary.hint=hint}
        secondaryAction=alt?.1 ?? .none;show(secondary,alt != nil);if let alt{retitle(secondary,alt.0)}
    }

    private func linkCopy(_ link:SetupLink)->(String,String) {
        switch link {
        case .idle:return Self.copy[1]
        case .openLid:return ("打开盒盖","两只耳机都留在盒内。开盖后若仍在等待，按回车键确认。")
        case .connecting:return (Self.copy[1].0,"请暂时保持盒盖打开。")
        case .closeLid:return ("合上盒盖","两只耳机都留在盒内。合盖后会自动继续，也可按回车键确认。")
        case .turnUpright:return ("竖起充电盒","把盖好的盒子顺时针转 90°，让它竖起来。")
        case .holdStill:return ("放稳充电盒","把盖好的盒子放到平整的表面，静置片刻。")
        case .connected:return ("已连接","请保持当前握姿。")
        }
    }
    private func show(_ view:NSView,_ visible:Bool){if view.isHidden == visible{view.isHidden = !visible}}
    private func retitle(_ button:RemoteButton,_ title:String){if button.title != title{button.title=title}}
    private func enable(_ button:RemoteButton,_ enabled:Bool){if button.isEnabled != enabled{button.isEnabled=enabled;button.needsDisplay=true}}
    private func reveal(_ view:NSView) {
        guard window.isVisible,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else{return}
        view.alphaValue=0
        NSAnimationContext.runAnimationGroup{context in context.duration=0.18;view.animator().alphaValue=1}
    }
    private func announce(_ text:String) {
        guard window.isVisible else{return}
        NSAccessibility.post(element:window,notification:.announcementRequested,userInfo:[.announcement:text,.priority:NSAccessibilityPriorityLevel.high.rawValue])
    }

    @objc private func backPressed(){go(to:step-1)}
    @objc private func primaryPressed(){perform(primaryAction)}
    @objc private func secondaryPressed(){perform(secondaryAction)}
    private func perform(_ action:Action) {
        waiting?.invalidate();waiting=nil
        switch action {
        case .none:break
        case .connect:onConnect?();apply()
        case .chooseAirPods:onChooseAirPods?()
        case .lidOpen:onLidOpen?()
        case .lidClosed:onLidClosed?()
        case .reconnect:go(to:1)
        case .openAccessibility:onRequestAccessibility?()
        case .calibrate:onCalibrate?()
        case .learnTap:onLearnTap?()
        case .next:go(to:step+1)
        case .finish:
            // The pointer can't move without Accessibility, so setup isn't done until it's allowed.
            guard state.accessibilityTrusted else{
                finishAfterAuthorization=true;go(to:0);return
            }
            finishAfterAuthorization=false
            completed=true
            onFinish?()
            if window.isVisible{window.close()}
        }
    }
}

// MARK: - Pieces

// Esc and ⌘W close the assistant from anywhere in it.
private final class SetupWindow:NSWindow {
    override func sendEvent(_ event:NSEvent) {
        if event.type == .keyDown {
            let modifiers=event.modifierFlags.intersection([.command,.control,.option,.shift])
            if (event.keyCode==53 && modifiers.isEmpty) || (modifiers == .command && event.charactersIgnoringModifiers == "w"){performClose(nil);return}
        }
        super.sendEvent(event)
    }
}

// The one "done" mark: a filled disc with a check, drawn in flipped coordinates.
private func setupCheckMark(_ rect:NSRect,disc:NSColor=HomePalette.ink,mark:NSColor=HomePalette.canvas) {
    disc.setFill();NSBezierPath(ovalIn:rect).fill()
    let unit=rect.width/20,path=NSBezierPath()
    path.move(to:NSPoint(x:rect.minX+6*unit,y:rect.minY+10.3*unit))
    path.line(to:NSPoint(x:rect.minX+8.6*unit,y:rect.minY+12.9*unit))
    path.line(to:NSPoint(x:rect.minX+14*unit,y:rect.minY+7.2*unit))
    path.lineWidth=1.7*unit;path.lineCapStyle = .round;path.lineJoinStyle = .round
    mark.setStroke();path.stroke()
}

private func setupCentered(_ text:String,at point:NSPoint,_ attributes:[NSAttributedString.Key:Any]) {
    let size=(text as NSString).size(withAttributes:attributes)
    (text as NSString).draw(at:NSPoint(x:point.x-size.width/2,y:point.y-size.height/2),withAttributes:attributes)
}

// Allow · Connect · Calibrate · Tap, as done, current and next.
private final class SetupSteps:NSView {
    private let names=["允许","连接","校准","敲击"]
    private var current = -1
    private var done=[Bool](repeating:false,count:4)
    private let font=NSFont.systemFont(ofSize:13),bold=NSFont.systemFont(ofSize:13,weight:.semibold)
    private let link:CGFloat=20,gap:CGFloat=8
    override var isFlipped:Bool{true}
    init(){super.init(frame:.zero);translatesAutoresizingMaskIntoConstraints=false}
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    func set(current:Int,done:[Bool]) {
        guard current != self.current || done != self.done else{return}
        self.current=current;self.done=done;needsDisplay=true
        let finished=names.indices.filter{done[$0] && $0 != current}.map{names[$0]}
        setAccessibilityLabel("第 \(current+1) 步，共 \(names.count) 步：\(names[current])"+(finished.isEmpty ? "":"。已完成："+finished.joined(separator:"、")))
    }
    override func isAccessibilityElement()->Bool{true}
    override func accessibilityRole()->NSAccessibility.Role?{.staticText}
    // Widths are reserved at the semibold weight so the row never shifts between steps.
    private func width(_ index:Int)->CGFloat{26+ceil((names[index] as NSString).size(withAttributes:[.font:bold]).width)}
    override var intrinsicContentSize:NSSize{NSSize(width:names.indices.reduce(0){$0+width($1)}+CGFloat(names.count-1)*(link+gap*2),height:20)}
    override func draw(_ dirtyRect:NSRect) {
        var x:CGFloat=0
        for index in names.indices {
            let now=index==current,reached=now || done[index]
            if index>0 {
                (reached ? HomePalette.ink:HomePalette.track).setFill()
                NSRect(x:x+gap,y:10,width:link,height:1).fill()
                x+=link+gap*2
            }
            let disc=NSRect(x:x,y:0,width:20,height:20)
            if done[index] && !now{setupCheckMark(disc)}
            else if now {
                HomePalette.ink.setFill();NSBezierPath(ovalIn:disc).fill()
                setupCentered("\(index+1)",at:NSPoint(x:disc.midX,y:disc.midY),[.font:NSFont.systemFont(ofSize:11,weight:.bold),.foregroundColor:HomePalette.canvas])
            } else {
                let ring=NSBezierPath(ovalIn:disc.insetBy(dx:0.75,dy:0.75));ring.lineWidth=1.5
                NSColor.tertiaryLabelColor.setStroke();ring.stroke()
                setupCentered("\(index+1)",at:NSPoint(x:disc.midX,y:disc.midY),[.font:NSFont.systemFont(ofSize:11,weight:.semibold),.foregroundColor:NSColor.secondaryLabelColor])
            }
            let label=names[index] as NSString,labelFont=now ? bold:font
            let size=label.size(withAttributes:[.font:labelFont])
            label.draw(at:NSPoint(x:x+26,y:floor(10-size.height/2)),withAttributes:[.font:labelFont,.foregroundColor:reached ? NSColor.labelColor:NSColor.secondaryLabelColor])
            x+=width(index)
        }
    }
}

// "已授权" and "已校准": the done mark with its word.
private final class SetupCheck:NSView {
    var text=""{didSet{if text != oldValue{setAccessibilityLabel(text);invalidateIntrinsicContentSize();needsDisplay=true}}}
    private let font=NSFont.systemFont(ofSize:13,weight:.semibold)
    override var isFlipped:Bool{true}
    init(){super.init(frame:.zero);translatesAutoresizingMaskIntoConstraints=false}
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    override func isAccessibilityElement()->Bool{true}
    override func accessibilityRole()->NSAccessibility.Role?{.staticText}
    override var intrinsicContentSize:NSSize{NSSize(width:ceil((text as NSString).size(withAttributes:[.font:font]).width)+26,height:20)}
    override func draw(_ dirtyRect:NSRect) {
        setupCheckMark(NSRect(x:0,y:1,width:18,height:18))
        let size=(text as NSString).size(withAttributes:[.font:font])
        (text as NSString).draw(at:NSPoint(x:26,y:floor(10-size.height/2)),withAttributes:[.font:font,.foregroundColor:NSColor.labelColor])
    }
}

// A miniature Accessibility list: AirPalm's switch, with the pointer over
// it until macOS reports the app as trusted.
private final class SetupAccessArt:NSView {
    var on=false{didSet{if on != oldValue{needsDisplay=true}}}
    override var isFlipped:Bool{true}
    init() {
        super.init(frame:.zero)
        setAccessibilityElement(true);setAccessibilityRole(.image)
        setAccessibilityLabel("正在把 AirPalm 拖入辅助功能列表")
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    override func draw(_ dirtyRect:NSRect) {
        let card=NSRect(x:round(bounds.midX-150),y:round(bounds.midY-74),width:300,height:148)
        let shape=NSBezierPath(roundedRect:card.insetBy(dx:0.5,dy:0.5),xRadius:12,yRadius:12)
        HomePalette.canvas.setFill();shape.fill()
        HomePalette.rule.setStroke();shape.lineWidth=1;shape.stroke()
        let hairline=1/(window?.backingScaleFactor ?? 2)
        func drawName(_ icon:NSRect,midY:CGFloat) {
            NSApp.applicationIconImage?.draw(in:icon,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
            let font=NSFont.systemFont(ofSize:13,weight:.medium),size=("AirPalm" as NSString).size(withAttributes:[.font:font])
            ("AirPalm" as NSString).draw(at:NSPoint(x:icon.maxX+10,y:floor(midY-size.height/2)),withAttributes:[.font:font,.foregroundColor:NSColor.labelColor])
        }
        var slot=NSRect.zero
        for row in 0..<3 {
            let frame=NSRect(x:card.minX+16,y:card.minY+8+CGFloat(row)*44,width:card.width-32,height:44)
            let icon=NSRect(x:frame.minX,y:frame.midY-12,width:24,height:24)
            let toggle=NSRect(x:frame.maxX-32,y:frame.midY-9,width:32,height:18)
            if row==1 {
                slot=frame.insetBy(dx:0,dy:5)
                if on{drawName(icon,midY:frame.midY)}
            } else {
                HomePalette.track.setFill()
                NSBezierPath(roundedRect:icon,xRadius:6,yRadius:6).fill()
                NSBezierPath(roundedRect:NSRect(x:icon.maxX+10,y:frame.midY-4,width:row==0 ? 96:72,height:8),xRadius:4,yRadius:4).fill()
            }
            if row != 1 || on{drawSwitch(toggle,on:row==1)}
            if row<2{HomePalette.rule.setFill();NSRect(x:icon.maxX+10,y:frame.maxY-hairline/2,width:frame.maxX-icon.maxX-10,height:hairline).fill()}
        }
        guard !on else{return}
        // An empty place in the list, and AirPalm on its way there.
        let place=NSBezierPath(roundedRect:slot,xRadius:8,yRadius:8)
        place.setLineDash([4,3],count:2,phase:0);place.lineWidth=1;HomePalette.track.setStroke();place.stroke()
        let dragged=NSRect(x:card.minX+66,y:slot.midY+10,width:148,height:44)
        NSGraphicsContext.saveGraphicsState()
        let shadow=NSShadow();shadow.shadowColor=NSColor.black.withAlphaComponent(0.25);shadow.shadowBlurRadius=10;shadow.shadowOffset=NSSize(width:0,height:-3);shadow.set()
        HomePalette.canvas.setFill();NSBezierPath(roundedRect:dragged,xRadius:10,yRadius:10).fill()
        NSGraphicsContext.restoreGraphicsState()
        let outline=NSBezierPath(roundedRect:dragged.insetBy(dx:0.5,dy:0.5),xRadius:10,yRadius:10);outline.lineWidth=1;HomePalette.rule.setStroke();outline.stroke()
        drawName(NSRect(x:dragged.minX+10,y:dragged.midY-12,width:24,height:24),midY:dragged.midY)
        let hand=NSCursor.closedHand.image
        hand.draw(in:NSRect(x:dragged.maxX-34,y:dragged.midY-hand.size.height/2,width:hand.size.width,height:hand.size.height),from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
    }
    private func drawSwitch(_ rect:NSRect,on:Bool) {
        (on ? HomePalette.ink:HomePalette.track).setFill()
        NSBezierPath(roundedRect:rect,xRadius:rect.height/2,yRadius:rect.height/2).fill()
        let knob=NSRect(x:on ? rect.maxX-rect.height+2:rect.minX+2,y:rect.minY+2,width:rect.height-4,height:rect.height-4)
        NSGraphicsContext.saveGraphicsState()
        let shadow=NSShadow();shadow.shadowColor=NSColor.black.withAlphaComponent(0.22);shadow.shadowBlurRadius=1.5;shadow.shadowOffset=NSSize(width:0,height:-0.5);shadow.set()
        (on ? HomePalette.canvas:NSColor.white).setFill();NSBezierPath(ovalIn:knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

// Each dot stands for one confirmed group. The first tap highlights its outline.
private final class SetupTapArt:NSView {
    var heard=0{didSet{if heard != oldValue{refresh()}}}
    var waiting=false{didSet{if waiting != oldValue{refresh()}}}
    init() {
        super.init(frame:.zero)
        setAccessibilityElement(true);setAccessibilityRole(.image)
        setAccessibilityLabel("已识别 0/\(ClosedCaseTapLearner.taps) 组双敲")
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    private func refresh(){
        needsDisplay=true
        setAccessibilityLabel("已识别 \(heard)/\(ClosedCaseTapLearner.taps) 组双敲"+(waiting ? "。已收到第一下。":""))
    }
    override func draw(_ dirtyRect:NSRect) {
        let size:CGFloat=36,gap:CGFloat=28,count=CGFloat(ClosedCaseTapLearner.taps)
        let left=round(bounds.midX-(count*size+(count-1)*gap)/2),y=round(bounds.midY-size/2)
        for index in 0..<ClosedCaseTapLearner.taps {
            let disc=NSRect(x:left+CGFloat(index)*(size+gap),y:y,width:size,height:size)
            if index<heard{NSColor.white.setFill();NSBezierPath(ovalIn:disc).fill()}
            else{
                let pending=index==heard && waiting
                let ring=NSBezierPath(ovalIn:disc.insetBy(dx:1,dy:1));ring.lineWidth=pending ? 3:2
                NSColor(white:1,alpha:pending ? 1:0.4).setStroke();ring.stroke()
            }
        }
    }
}

private final class SetupTargetArt:NSView {
    var done=false{didSet{if done != oldValue{needsDisplay=true}}}
    override var isFlipped:Bool{true}
    init() {
        super.init(frame:.zero)
        setAccessibilityElement(true);setAccessibilityRole(.image)
        setAccessibilityLabel("屏幕上的三个校准点。1 在中央，2 在右边缘，3 在上边缘。")
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    override func draw(_ dirtyRect:NSRect) {
        let screen=NSRect(x:round(bounds.midX-152),y:round(bounds.midY-95),width:304,height:190)
        HomePalette.screen.setFill();NSBezierPath(roundedRect:screen,xRadius:12,yRadius:12).fill()
        let inner=screen.insetBy(dx:14,dy:14),grid=NSBezierPath()
        for i in 1..<3 {
            let x=inner.minX+inner.width*CGFloat(i)/3,y=inner.minY+inner.height*CGFloat(i)/3
            grid.move(to:NSPoint(x:x,y:inner.minY));grid.line(to:NSPoint(x:x,y:inner.maxY))
            grid.move(to:NSPoint(x:inner.minX,y:y));grid.line(to:NSPoint(x:inner.maxX,y:y))
        }
        NSColor(white:1,alpha:0.06).setStroke();grid.lineWidth=1;grid.stroke()
        let points=[NSPoint(x:inner.midX,y:inner.midY),NSPoint(x:inner.maxX-14,y:inner.midY),NSPoint(x:inner.midX,y:inner.minY+14)]
        let guide=NSBezierPath()
        for end in points.dropFirst(){guide.move(to:points[0]);guide.line(to:end)}
        guide.setLineDash([2,5],count:2,phase:0);guide.lineWidth=1.5;guide.lineCapStyle = .round
        NSColor(white:1,alpha:0.24).setStroke();guide.stroke()
        let font=NSFont.systemFont(ofSize:12,weight:.bold)
        for (index,point) in points.enumerated() {
            let disc=NSRect(x:point.x-12,y:point.y-12,width:24,height:24)
            if done{setupCheckMark(disc,disc:NSColor(white:1,alpha:0.92),mark:HomePalette.screen);continue}
            if index==0 {
                HomePalette.laser.withAlphaComponent(0.22).setFill();NSBezierPath(ovalIn:disc.insetBy(dx:-6,dy:-6)).fill()
                HomePalette.laser.setFill();NSBezierPath(ovalIn:disc).fill()
            } else {
                HomePalette.screen.setFill();NSBezierPath(ovalIn:disc).fill()
                let ring=NSBezierPath(ovalIn:disc.insetBy(dx:0.75,dy:0.75));ring.lineWidth=1.5
                NSColor(white:1,alpha:0.45).setStroke();ring.stroke()
            }
            setupCentered("\(index+1)",at:point,[.font:font,.foregroundColor:NSColor(white:1,alpha:index==0 ? 1:0.8)])
        }
    }
}
