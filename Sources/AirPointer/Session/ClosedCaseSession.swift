import AppKit
import ApplicationServices
import JavaScriptCore
import CryptoKit
import AVFoundation

struct ClosedCasePointerFilter{
    private var previous:CGPoint?,filtered:CGPoint?,time:Double?
    private var velocity=CGPoint.zero
    mutating func feed(_ point:CGPoint,at stamp:Double)->CGPoint{
        guard point.x.isFinite,point.y.isFinite,stamp.isFinite else{return filtered ?? CGPoint(x:0.5,y:0.5)}
        guard let previous,let filtered,let time else{
            self.previous=point;self.filtered=point;self.time=stamp;return point
        }
        let dt=stamp-time
        guard dt>0 else{return filtered}
        if dt>0.25{self=ClosedCasePointerFilter();return feed(point,at:stamp)}
        func alpha(_ cutoff:Double)->Double{dt/(dt+1/(2 * .pi * cutoff))}
        let derivativeAlpha=alpha(3)
        velocity.x+=derivativeAlpha*((point.x-previous.x)/dt-velocity.x)
        velocity.y+=derivativeAlpha*((point.y-previous.y)/dt-velocity.y)
        // Smoother at rest (was 3.5 Hz / 8). Tune with `defaults write local.airpalm smoothingMinCutoff/smoothingBeta`.
        let cutoff=min(25,Self.tuning("smoothingMinCutoff",1.2,0.2...10)+Self.tuning("smoothingBeta",14,0...60)*hypot(velocity.x,velocity.y)),a=alpha(cutoff)
        let next=CGPoint(x:filtered.x+a*(point.x-filtered.x),y:filtered.y+a*(point.y-filtered.y))
        self.previous=point;self.filtered=next;self.time=stamp;return next
    }
    static func tuning(_ key:String,_ fallback:Double,_ range:ClosedRange<Double>)->Double{
        guard UserDefaults.standard.object(forKey:key) != nil else{return fallback}
        let value=UserDefaults.standard.double(forKey:key)
        return value.isFinite ? min(range.upperBound,max(range.lowerBound,value)):fallback
    }
}

// Settings for smoothing, taps and twist-to-scroll. Read live, so Settings changes apply at once.
enum PointerExtras{
    static let defaults:[String:Any]=["smoothingMinCutoff":1.2,"smoothingBeta":14.0,"glideTime":0.03,
                                      "backTapRightClick":true,"twistScroll":true,"scrollSpeed":1.0,"scrollReverse":false]
    static func flag(_ key:String)->Bool{UserDefaults.standard.object(forKey:key) as? Bool ?? (defaults[key] as? Bool ?? false)}
    static var backTapRightClick:Bool{flag("backTapRightClick")}
    static var twistScroll:Bool{flag("twistScroll")}
    static var scrollReverse:Bool{flag("scrollReverse")}
    static var scrollSpeed:Double{ClosedCasePointerFilter.tuning("scrollSpeed",1,0.2...4)}
    static var frontTapFirmness:Double{
        ClosedCasePointerFilter.tuning("frontTapFirmness",ClosedCaseTapDetector.frontTapDefault,ClosedCaseTapDetector.frontTapRange)
    }
    // The weakest push that counts as a back tap. Shifting your grip is usually softer.
    static var backTapFirmness:Double{ClosedCasePointerFilter.tuning("backTapFirmness",0.25,0.15...0.8)}
    // Twist past this many degrees to start scrolling; it stops 5° inside it.
    static let twistStart=15.0
    static func resetSmoothing(){for key in ["smoothingMinCutoff","smoothingBeta","glideTime"]{UserDefaults.standard.removeObject(forKey:key)}}
}

func readClosedCaseMotionPipe(_ stream:FileHandle) throws ->Data?{
    var bytes=[UInt8](repeating:0,count:32768)
    let count=Darwin.read(stream.fileDescriptor,&bytes,bytes.count)
    if count<0{
        if errno==EAGAIN || errno==EWOULDBLOCK || errno==EINTR{return nil}
        throw LessonError.message("运动数据连接已结束。")
    }
    return count>0 ? Data(bytes.prefix(count)):nil
}
func closedCaseConnectionFresh(reportAge:Double,sensorAges:[Double],motionAge:Double)->Bool{
    reportAge>=0 && reportAge<2 && sensorAges.count==2 &&
        (motionAge<0.5 || sensorAges.allSatisfy{$0>=0 && $0+reportAge<1})
}
func closedCaseShouldPause(motionAge:Double)->Bool{motionAge>2}
func closedCaseInCaseReports(_ value:Any?)->[(uptime:Double,primary:Int,secondary:Int)]{
    (value as? [[String:Any]] ?? []).compactMap{report in
        guard let uptime=report["received_uptime"] as? Double,let primary=report["primary_code"] as? Int,
              let secondary=report["secondary_code"] as? Int else{return nil}
        return (uptime,primary,secondary)
    }
}
func closedCaseTilt(_ a:[Double],_ b:[Double])->Double{
    let aa:Double=a.map{$0*$0}.reduce(0,+),bb:Double=b.map{$0*$0}.reduce(0,+),ab:Double=zip(a,b).map(*).reduce(0,+)
    let n=sqrt(aa*bb)
    return n>0 ? acos(max(-1,min(1,ab/n)))*180/Double.pi:0
}
func closedCaseUpright(_ g:[Double],closed:[Double],held:[Double]?)->Bool{
    closedCaseTilt(g,closed)>=35 || held.map{closedCaseTilt(g,$0)<=30} == true
}
final class TapClickSound {
    static let shared=TapClickSound()
    // A running engine starts a sound at once, where AVAudioPlayer holds its caller about 30 ms every time. Its queue keeps
    // Core Audio off the pointer's main run loop. It only ever uses the output: touching its input would open a microphone.
    private let engine=AVAudioEngine(),node=AVAudioPlayerNode(),queue=DispatchQueue(label:"airpalm.click-sound",qos:.userInteractive)
    private let buffer:AVAudioPCMBuffer?
    var loaded:Bool{buffer != nil}
    private init(){
        buffer=Bundle.main.url(forResource:"TapClick",withExtension:"wav").flatMap{url in
            guard let file=try? AVAudioFile(forReading:url),
                  let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)),
                  (try? file.read(into:buffer)) != nil else{return nil}
            return buffer
        }
        if let buffer{engine.attach(node);engine.connect(node,to:engine.mainMixerNode,format:buffer.format)}
    }
    // A change of output stops the engine, so anything that needs it brings it back.
    private func run(){
        guard buffer != nil,!engine.isRunning else{return}
        if (try? engine.start()) != nil{node.play()}
    }
    func start(){queue.async{self.run()}}
    func stop(){queue.async{self.node.stop();self.engine.stop()}}
    func play(){queue.async{
        self.run()
        if let buffer=self.buffer,self.engine.isRunning{self.node.scheduleBuffer(buffer,at:nil,options:.interrupts)}
    }}
}
func closedCaseLidClosed(_ reports:[(uptime:Double,primary:Int,secondary:Int)])->Bool{
    var closed=false,index=0
    while index<reports.count{
        let report=reports[index]
        if report.primary==3 || report.secondary==3{closed=true}
        else if index+1<reports.count,report.primary==2,report.secondary==2,reports[index+1].primary==2,
                reports[index+1].secondary==2,(0...0.5).contains(reports[index+1].uptime-report.uptime){
            closed.toggle();index+=2;continue
        }
        index+=1
    }
    return closed
}

func loadClosedCaseCalibration(from url:URL,grip:URL,target:URL,
                              completion:@escaping(String?,[String:Any]?,[String:Any]?)->Void){
    DispatchQueue.global(qos:.utility).async{
        let hash=(try? Data(contentsOf:target)).map{SHA256.hash(data:$0).map{String(format:"%02x",$0)}.joined()}
        func saved(_ url:URL)->[String:Any]?{
            guard let hash,let data=try? Data(contentsOf:url),let value=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
                  value["target_sha256"] as? String==hash else{return nil}
            return value
        }
        let calibration=saved(url).flatMap{value->[String:Any]? in
            guard let time=value["updated_unix"] as? Double,(0..<7*86400).contains(Date().timeIntervalSince1970-time) else{return nil}
            return value
        }
        let edges=saved(grip)
        DispatchQueue.main.async{completion(hash,calibration,edges)}
    }
}
func saveClosedCaseJSON(_ value:[String:Any],to url:URL,onError:((String)->Void)?=nil){
    DispatchQueue.global(qos:.utility).async{
        do{
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONSerialization.data(withJSONObject:value,options:.prettyPrinted).write(to:url,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        }catch{
            let message="Couldn’t save \(url.lastPathComponent): \(error.localizedDescription)"
            NSLog("%@",message)
            if let onError{DispatchQueue.main.async{onError(message)}}
        }
    }
}

func makeClosedCaseMotionContext(onError:((String)->Void)?=nil) throws -> JSContext {
    guard let url=Bundle.main.url(forResource:"ClosedCaseOrientation",withExtension:"js"),let context=JSContext() else{
        throw LessonError.message("缺少合盒运动组件。")
    }
    let source=try String(contentsOf:url,encoding:.utf8).replacingOccurrences(of:"export ",with:"")
    context.exceptionHandler={ context,error in
        context?.exception=error
        onError?(error?.toString() ?? "无法转换运动数据。")
    }
    context.evaluateScript(source+"\nvar rawFusion=new Orientation(); var rawGrip=new Grip();")
    guard context.exception==nil else{throw LessonError.message("无法加载运动组件。")}
    return context
}

final class ClosedCaseMotion {
    let context:JSContext
    static func make(onError:((String)->Void)?=nil) throws -> ClosedCaseMotion {
        ClosedCaseMotion(context:try makeClosedCaseMotionContext(onError:onError))
    }
    init(context:JSContext){self.context=context}
    var fusionReady:Bool{context.evaluateScript("rawFusion.ready")?.toBool()==true}
    var needsFirstOffset:Bool{context.evaluateScript("rawFusion.seed===null && !rawFusion.ready")?.toBool()==true}
    var edgesWithoutCenter:Bool{context.evaluateScript("rawGrip.edges!==null && !rawGrip.center")?.toBool()==true}
    var measured:Int{Int(context.evaluateScript("rawFusion.measured")?.toInt32() ?? 0)}
    var gripEdges:[String:Any]?{context.evaluateScript("rawGrip.edges")?.toDictionary() as? [String:Any]}
    var gripGravity:[Double]?{(context.evaluateScript("rawGrip.gravity")?.toArray() as? [Double]).flatMap{$0.count==3 ? $0:nil}}
    var accelVector:[Double]?{(context.evaluateScript("rawFusion.accel&&rawFusion.accel.vector")?.toArray() as? [Double]).flatMap{$0.count==3 ? $0:nil}}
    var calibrationValues:[String:Any]?{context.evaluateScript("({bias:rawFusion.bias,gravity:rawFusion.accel.vector})")?.toDictionary() as? [String:Any]}
    var settling:[String:Any]?{context.evaluateScript("rawFusion.settling()")?.toDictionary() as? [String:Any]}
    var lastException:String?{
        guard let error=context.exception else{return nil}
        context.exception=nil;return error.toString()
    }
    func loadCalibration(_ saved:[String:Any]){
        context.setObject(saved,forKeyedSubscript:"savedCalibration" as NSString)
        context.evaluateScript("rawFusion=new Orientation(savedCalibration)")
    }
    func loadGrip(_ saved:[String:Any]){
        context.setObject(saved,forKeyedSubscript:"savedGrip" as NSString)
        context.evaluateScript("rawGrip=new Grip(savedGrip)")
    }
    func resetGrip(keepingEdges:Bool=false){
        context.evaluateScript(keepingEdges ? "rawGrip=new Grip(rawGrip.edges)":"rawGrip=new Grip()")
    }
    func run(_ script:String)->JSValue?{
        context.exception=nil
        let value=context.evaluateScript(script)
        return context.exception==nil ? value:nil
    }
    func applyOverlayPoses(center:Pose,right:Pose,up:Pose)->String?{
        context.setObject([center,right,up].map{[$0.w,$0.x,$0.y,$0.z]},forKeyedSubscript:"capturedPoses" as NSString)
        _=run("rawGrip=new Grip();rawGrip.setCenter(capturedPoses[0],rawFusion.referenceGravity);rawGrip.setAxis('right',capturedPoses[1]);rawGrip.setAxis('up',capturedPoses[2])")
        return lastException
    }
    func recenter(to pose:[Double],force:Bool=false)->Bool?{
        context.setObject(pose,forKeyedSubscript:"capturedCenter" as NSString)
        let value=run("rawGrip.recenter(capturedCenter,rawFusion.referenceGravity,\(force))")
        if lastException != nil{return nil}
        return value?.toBool()
    }
    func feed(_ rows:[[Double]])->[String:Any]?{
        context.setObject(rows,forKeyedSubscript:"rawRows" as NSString)
        return run("""
        for(const row of rawRows)rawFusion.feed(row);
        ({ready:rawFusion.ready,generation:rawFusion.generation,measured:rawFusion.measured,
          gyro:rawFusion.last[12] || {},accel:rawFusion.last[11] || {},g:rawFusion.accel&&rawFusion.accel.vector,
          point:rawGrip.point(rawFusion.q),roll:rawGrip.roll(rawFusion.q),q:rawFusion.q,edges:rawGrip.edges!==null})
        """)?.toDictionary() as? [String:Any]
    }
}

struct ClosedCaseSessionLaunch:Equatable{
    var fromNotch=false
    var afterLoss=false
    func pointsWhenReady(setupVisible:Bool)->Bool{fromNotch || !setupVisible}
}

func runClosedCaseStageChecks()throws {
    let links:[(ClosedCaseStage,SetupLink)]=[
        (.off,.idle),(.openLid,.openLid),(.connecting,.connecting),(.closeLid,.closeLid),
        (.settling,.turnUpright),(.holding,.holdStill),(.calibrating,.connected),(.ready,.connected),(.pointing,.connected)
    ]
    for (stage,link) in links where stage.setupLink != link{
        throw LessonError.message("Stage \(stage) should map to setup link \(link).")
    }
    guard !ClosedCaseSessionLaunch().pointsWhenReady(setupVisible:true),ClosedCaseSessionLaunch(fromNotch:true).pointsWhenReady(setupVisible:true) else{
        throw LessonError.message("Sessions started during setup must not auto-point; notch starts should.")
    }
}

func closedCaseAppendingHandle(_ url:URL) throws -> FileHandle {
    let descriptor=open(url.path,O_WRONLY|O_APPEND|O_CREAT,0o600)
    guard descriptor>=0 else{throw CocoaError(.fileWriteNoPermission,userInfo:[NSFilePathErrorKey:url.path])}
    return FileHandle(fileDescriptor:descriptor,closeOnDealloc:true)
}

final class ClosedCaseHelperLog {
    let limit:Int
    private let folder:URL
    private var handle:FileHandle?,written=0,rotated=false
    init(folder:URL,limit:Int=1<<20) throws {
        self.folder=folder;self.limit=limit
        handle=try closedCaseAppendingHandle(folder.appendingPathComponent("native.log"))
    }
    func attach(_ pipe:Pipe) {
        pipe.fileHandleForReading.readabilityHandler={ reading in
            let data=reading.availableData
            if data.isEmpty{reading.readabilityHandler=nil;try? self.handle?.close();self.handle=nil}else{self.write(data)}
        }
    }
    func write(_ data:Data) {
        if written+data.count>limit {
            let current=folder.appendingPathComponent("native-recent.log")
            if rotated {
                let older=folder.appendingPathComponent("native-recent.1.log")
                try? FileManager.default.removeItem(at:older);try? FileManager.default.moveItem(at:current,to:older)
            }
            try? handle?.close();handle=try? closedCaseAppendingHandle(current);written=0;rotated=true
        }
        try? handle?.write(contentsOf:data);written+=data.count
    }
}

func pruneClosedCaseSessions(in root:URL,keeping count:Int) {
    let keys:[URLResourceKey]=[.creationDateKey,.isDirectoryKey]
    guard let entries=try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:keys,options:[.skipsHiddenFiles]) else{return}
    func created(_ url:URL)->Date{(try? url.resourceValues(forKeys:[.creationDateKey]).creationDate) ?? .distantPast}
    let sessions=entries.filter{UUID(uuidString:$0.lastPathComponent) != nil && (try? $0.resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true}
    for folder in sessions.sorted(by:{created($0)>created($1)}).dropFirst(max(0,count)){try? FileManager.default.removeItem(at:folder)}
}

func runClosedCaseNativeChecks() throws {
    let temporary=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true)
    defer{try? FileManager.default.removeItem(at:temporary)}
    guard ClosedCaseAirPods.toolOutput("/bin/echo",["ok"],timeout:5)==Data("ok\n".utf8) else{throw LessonError.message("A system tool’s output should come back.")}
    guard ClosedCaseAirPods.toolOutput("/usr/bin/false",[],timeout:5)==nil else{throw LessonError.message("A failed system tool should give nothing.")}
    let toolBegan=ProcessInfo.processInfo.systemUptime
    guard ClosedCaseAirPods.toolOutput("/bin/sleep",["5"],timeout:0.2)==nil,ProcessInfo.processInfo.systemUptime-toolBegan<2 else{throw LessonError.message("A hung system tool should time out.")}
    let first=Data("1,11,1000000,1,0,0,100000\n".utf8)
    let pipe=Pipe();defer{try? pipe.fileHandleForReading.close();try? pipe.fileHandleForWriting.close()}
    let flags=fcntl(pipe.fileHandleForReading.fileDescriptor,F_GETFL)
    guard flags>=0,fcntl(pipe.fileHandleForReading.fileDescriptor,F_SETFL,flags|O_NONBLOCK)==0,
          try readClosedCaseMotionPipe(pipe.fileHandleForReading)==nil else{throw LessonError.message("An empty live pipe must not block.")}
    try pipe.fileHandleForWriting.write(contentsOf:first)
    guard try readClosedCaseMotionPipe(pipe.fileHandleForReading)==first,
          try readClosedCaseMotionPipe(pipe.fileHandleForReading)==nil else{throw LessonError.message("Live pipe data must remain ordered without polling delays.")}
    try pipe.fileHandleForWriting.close()
    guard try readClosedCaseMotionPipe(pipe.fileHandleForReading)==nil else{throw LessonError.message("Live pipe must finish cleanly.")}
    guard closedCaseConnectionFresh(reportAge:1.05,sensorAges:[0.01,0.02],motionAge:0.01),
          !closedCaseConnectionFresh(reportAge:3,sensorAges:[0,0],motionAge:0.01),
          !closedCaseShouldPause(motionAge:1.9),
          closedCaseShouldPause(motionAge:2.01) else{
        throw LessonError.message("Live motion freshness and bounded delivery-gap handling failed.")
    }
    func frame(_ status:UInt8,_ lid:UInt8,model:[UInt8]=[0x27,0x20],length:Int=29)->[UInt8]{
        Array(([0x4C,0,7,0x19,1]+model+[status,0x99,0x8F,lid,0,4]+[UInt8](repeating:0,count:16)).prefix(length))
    }
    guard closedCaseLidOpen(frame(0x24,0x11),productID:0x2027)==true,closedCaseLidOpen(frame(0x62,0x32),productID:0x2027)==true,
          closedCaseLidOpen(frame(0x24,0x19),productID:0x2027)==false,closedCaseLidOpen(frame(0x02,0x11),productID:0x2027)==nil,
          closedCaseLidOpen(frame(0x24,0x11,model:[0x14,0x20]),productID:0x2027)==nil,closedCaseLidOpen(frame(0x24,0x11,model:[0x14,0x20]),productID:0x2014)==true,
          closedCaseLidOpen(frame(0x24,0x11,length:27),productID:0x2027)==nil else{
        throw LessonError.message("The lid broadcast must be read only for this model with an earbud in the case.")
    }
    let fifthGeneration:[(id:UInt16,model:String)]=[
        (0x2030,"AirPods 5（无线充电盒版，实验支持）"),
        (0x2032,"AirPods 5（无线充电盒版，实验支持）"),
        (0x2036,"AirPods 5（USB-C 充电盒版，实验支持）"),
        (0x2037,"AirPods 5（USB-C 充电盒版，实验支持）")
    ]
    for (id,model) in fifthGeneration {
        let product=String(format:"0x%04X",Int(id))
        let device=["device_vendorID":"0x004C","device_productID":product,"device_address":"00-11-22-33-44-55"]
        let sameNameCase=["device_vendorID":"0x004C","device_address":"00:11:22:33:44:56"]
        let foreign=["device_vendorID":"0x1234","device_productID":product,"device_address":"00:11:22:33:44:57"]
        let unknown=["device_vendorID":"0x004C","device_productID":"0x2031","device_address":"00:11:22:33:44:58"]
        let listing=["SPBluetoothDataType":[[
            "controller_properties":["controller_state":"attrib_on"],
            "device_connected":[["Renamed device":device],["Renamed device":sameNameCase]],
            "device_not_connected":[["Renamed device":device],["AirPods 5":foreign],["AirPods 5":unknown]]
        ]]]
        guard let survey=ClosedCaseAirPods.parse(try JSONSerialization.data(withJSONObject:listing)),
              survey.pairs.count==1,let pair=survey.pairs.first,pair.connected,pair.productID==id,pair.model==model,
              !ClosedCaseAirPods.tested.contains(id),CaseStepArt.family(productID:id) == .airpods,
              ClosedCaseAirPods.choose(survey,saved:"00-11-22-33-44-55") == .chosen(pair) else{
            throw LessonError.message("AirPods 5 pairing must identify only the matching paired device for \(product).")
        }
        let modelBytes=[UInt8(id & 0xFF),UInt8(id >> 8)]
        let opened=frame(0x24,0x11,model:modelBytes),closed=frame(0x24,0x19,model:modelBytes)
        let selected=UUID(),other=UUID()
        var wake=ClosedCaseLidWake(pair:pair)
        guard closedCaseLidOpen(opened,productID:id)==true,closedCaseLidOpen(closed,productID:id)==false,
              closedCaseLidOpen(opened,productID:id ^ 0x02)==nil,
              !wake.observe(opened,name:nil,id:selected,at:0),
              !wake.observe(opened,name:"Nearby pair",id:other,at:0.1),
              !wake.observe(opened,name:"Renamed device",id:selected,at:0.2),
              !wake.observe(closed,name:"Renamed device",id:selected,at:0.3),
              !wake.observe(opened,name:"Renamed device",id:selected,at:0.4),
              !wake.observe(opened,name:"Renamed device",id:other,at:0.5),
              !wake.observe(opened,name:"Renamed device",id:selected,at:3.0),
              wake.observe(opened,name:"Renamed device",id:selected,at:3.3) else{
            throw LessonError.message("AirPods 5 lid wake must use two timely open reports from the same matching peripheral (\(product)).")
        }
    }
    func lid(_ timeline:[(Double,Int,Int)])->Bool{closedCaseLidClosed(timeline.map{(uptime:$0.0,primary:$0.1,secondary:$0.2)})}
    let closedOnce:[(Double,Int,Int)]=[(0,2,2),(4.6,2,2),(4.7,2,2)]
    let closedTwice:[(Double,Int,Int)]=[(0,2,2),(1.1,2,2),(1.2,2,2),(2.3,2,2),(2.4,2,2),(12.8,2,2),(12.9,2,2),(16.7,2,3)]
    let budLifted:[(Double,Int,Int)]=[(0,2,2),(2.8,1,2),(2.9,1,2),(3.1,2,2),(4.7,2,2),(4.7,2,2),(8.7,2,3)]
    let reported=try JSONSerialization.jsonObject(with:Data(#"[{"received_uptime":1.5,"primary_code":2,"secondary_code":2,"source_opcode":6},{"primary_code":2}]"#.utf8))
    guard closedCaseInCaseReports(reported).count==1,
          !lid([]),!lid(Array(closedOnce.prefix(2))),lid(closedOnce),!lid([(0,2,2),(4.6,2,2),(5.4,2,2)]),
          !lid([(4.7,2,2),(4.6,2,2)]),
          lid(Array(closedTwice.prefix(3))),!lid(Array(closedTwice.prefix(5))),lid(Array(closedTwice.prefix(7))),lid(closedTwice),
          !lid(Array(budLifted.prefix(5))),lid(Array(budLifted.prefix(6))),lid([(0,2,2),(9,2,3)]) else{
        throw LessonError.message("The lid must follow paired in-case reports and ignore an earbud lifted out.")
    }
    let listing:[String:Any]=["SPBluetoothDataType":[[
        "controller_properties":["controller_state":"attrib_on"],
        "device_connected":[["Test AirPods Pro":["device_vendorID":"0x004C","device_productID":"0x2027","device_address":"0a-1b-2c-3d-4e-5f"]],
                            ["Test AirPods Pro":["device_address":"0A:1B:2C:3D:4E:60"]],
                            ["Keyboard":["device_vendorID":"0x3434","device_productID":"0x2027","device_address":"0A:1B:2C:3D:4E:61"]]],
        "device_not_connected":[["Spare AirPods Pro":["device_vendorID":"0x004C","device_productID":"0x2024","device_address":"0A:1B:2C:3D:4E:62"]],
                                ["AirPods":["device_vendorID":"0x004C","device_productID":"0x2002","device_address":"0A:1B:2C:3D:4E:63"]]]]]]
    guard let survey=ClosedCaseAirPods.parse(try JSONSerialization.data(withJSONObject:listing)),survey.poweredOn,
          survey.pairs.map(\.address)==["0A:1B:2C:3D:4E:5F","0A:1B:2C:3D:4E:62"],survey.pairs.map(\.connected)==[true,false],
          survey.pairs[1].title=="Spare AirPods Pro · AirPods Pro 2" else{
        throw LessonError.message("Paired AirPods must be found by vendor and product ID, not by name.")
    }
    let bothConnected=ClosedCaseAirPods.Survey(poweredOn:true,pairs:survey.pairs.map{ClosedCaseAirPods(name:$0.name,model:$0.model,address:$0.address,connected:true,productID:$0.productID)})
    guard ClosedCaseAirPods.choose(survey,saved:"0a:1b:2c:3d:4e:62") == .chosen(survey.pairs[1]),
          ClosedCaseAirPods.choose(survey,saved:nil) == .chosen(survey.pairs[0]),
          ClosedCaseAirPods.choose(bothConnected,saved:"0A:1B:2C:3D:4E:99") == .several,
          ClosedCaseAirPods.choose(ClosedCaseAirPods.Survey(poweredOn:true,pairs:[]),saved:"0A:1B:2C:3D:4E:5F") == .missing,
          ClosedCaseAirPods.choose(ClosedCaseAirPods.Survey(poweredOn:false,pairs:survey.pairs),saved:nil) == .bluetoothOff,
          ClosedCaseAirPods.choose(nil,saved:nil) == .unreadable,
          Set([ClosedCaseAirPods.Choice.missing,.several,.bluetoothOff,.unreadable].compactMap(\.failure)).count==4,
          Set((2...6).map(ClosedCaseAirPods.restoreFailure)).count==5,
          [0,46].allSatisfy({ClosedCaseAirPods.helperFailure($0,stopping:false)==nil}),
          [50,51,52,nil].allSatisfy({ClosedCaseAirPods.helperFailure($0,stopping:true)==nil && ClosedCaseAirPods.helperFailure($0,stopping:false) != nil}),
          [35,40,42,43,44].allSatisfy({ClosedCaseAirPods.lostContact($0)}),
          ([0,25,26,30,46,50,53,nil] as [Int32?]).allSatisfy({!ClosedCaseAirPods.lostContact($0)}),
          Set([2,3,10,12,20,21,22,23,24,25,26,27,28,30,31,32,34,35,36,40,41,42,43,44,45,50,51,52,53].compactMap{ClosedCaseAirPods.helperFailure($0,stopping:false)}).count==29 else{
        throw LessonError.message("Choosing AirPods, or wording why none could be chosen, failed.")
    }
    let logs=temporary.appendingPathComponent("logs",isDirectory:true)
    try FileManager.default.createDirectory(at:logs,withIntermediateDirectories:true)
    let helperLog=try ClosedCaseHelperLog(folder:logs,limit:100)
    for index in 0..<40{helperLog.write(Data(String(format:"line %02d of the helper log\n",index).utf8))}
    let head=try String(contentsOf:logs.appendingPathComponent("native.log"),encoding:.utf8)
    let recent=try String(contentsOf:logs.appendingPathComponent("native-recent.log"),encoding:.utf8)
    let sizes=try FileManager.default.contentsOfDirectory(atPath:logs.path).map{try Data(contentsOf:logs.appendingPathComponent($0)).count}
    guard head.hasPrefix("line 00"),recent.hasSuffix("line 39 of the helper log\n"),sizes.count==3,sizes.allSatisfy({$0<=100}) else{
        throw LessonError.message("The helper log did not keep its start and latest output within its bound.")
    }
    let sessions=temporary.appendingPathComponent("sessions",isDirectory:true)
    var made:[URL]=[]
    for index in 0..<4 {
        let folder=sessions.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try (folder as NSURL).setResourceValue(Date(timeIntervalSince1970:Double(1_000_000+index*60)),forKey:.creationDateKey)
        made.append(folder)
    }
    let keep=sessions.appendingPathComponent("notes",isDirectory:true)
    try FileManager.default.createDirectory(at:keep,withIntermediateDirectories:true)
    pruneClosedCaseSessions(in:sessions,keeping:2)
    let left=Set(try FileManager.default.contentsOfDirectory(atPath:sessions.path))
    guard left==Set([made[2].lastPathComponent,made[3].lastPathComponent,"notes"]) else{
        throw LessonError.message("Session pruning did not keep exactly the newest sessions.")
    }
    let context=try makeClosedCaseMotionContext()
    context.evaluateScript("""
    var seq=0,stamp=1000000;
    function sample(g,w){stamp+=20000;rawFusion.feed([++seq,11,stamp,stamp/1e6,...g.map(x=>Math.round(x*1e5))]);rawFusion.feed([++seq,12,stamp+3759,stamp/1e6,...w.map(x=>Math.round(x*1e5))]);}
    for(let i=0;i<110;i++)sample([0,0,1],[0.8,-0.3,0.4]);
    for(let i=0;i<50;i++)sample([0,0,1],[0.8,-0.3,30.4]);
    """)
    guard context.exception==nil,context.evaluateScript("rawFusion.ready")?.toBool()==true else{
        throw LessonError.message("Native JavaScript motion initialization failed.")
    }
    let degrees=context.evaluateScript("norm(rotation(rawFusion.q))*180/Math.PI")?.toDouble() ?? 0
    guard abs(degrees-30)<0.04 else{throw LessonError.message("Native raw orientation scale or integration failed.")}
    let warm=context.evaluateScript("JSON.stringify({bias:rawFusion.bias,q:rawFusion.q})")?.toString()
    context.evaluateScript("rawGrip=new Grip()")
    guard context.evaluateScript("rawFusion.ready")?.toBool()==true,
          context.evaluateScript("JSON.stringify({bias:rawFusion.bias,q:rawFusion.q})")?.toString()==warm else{
        throw LessonError.message("Opening closed-case grip calibration must preserve connection warm-up.")
    }
    let value=context.evaluateScript("({gyro:rawFusion.last[12],accel:rawFusion.last[11],point:[0.5,0.25],generation:rawFusion.generation})")?.toDictionary() as? [String:Any]
    guard let gyro=value?["gyro"] as? [String:Any],let host=gyro["host"] as? Double,host>0,
          let point=value?["point"] as? [Double],point==[0.5,0.25],value?["generation"] as? Int == 1 else{
        throw LessonError.message("Native motion bridge types failed.")
    }
    context.setObject([[1.0,11.0,5000000.0,5.0,0.0,0.0,100000.0]],forKeyedSubscript:"rawRows" as NSString)
    context.evaluateScript("for(const row of rawRows)rawFusion.feed(row)")
    guard context.exception==nil else{throw LessonError.message("Native sample array conversion failed.")}
    context.evaluateScript("rawGrip.setCenter(rawFusion.q);rawGrip.setAxis('right',rawFusion.q)")
    guard context.exception != nil else{throw LessonError.message("Native calibration errors must remain recoverable.")}
    context.exception=nil
    context.evaluateScript("rawGrip=new Grip()")
    guard context.exception==nil else{throw LessonError.message("Native calibration did not recover after a rejected pose.")}
    let dropped=try makeClosedCaseMotionContext()
    dropped.evaluateScript("""
    var seq=0,stamp=1000000;
    function sample(g,w){stamp+=20000;rawFusion.feed([++seq,11,stamp,stamp/1e6,...g.map(x=>Math.round(x*1e5))]);rawFusion.feed([++seq,12,stamp+3759,stamp/1e6,...w.map(x=>Math.round(x*1e5))]);}
    for(let i=0;i<110;i++)sample([0,0,1],[0,0,0]);
    var before=[...rawFusion.q];stamp+=1500000;
    for(let i=0;i<50;i++)sample([0,0,1],[0,0,30]);
    var short={generation:rawFusion.generation,degrees:norm(rotation(multiply(inverse(before),rawFusion.q)))*180/Math.PI};
    stamp+=2500000;sample([0,0,1],[0,0,0]);
    """)
    let short=dropped.evaluateScript("short")?.toDictionary() as? [String:Any]
    guard dropped.exception==nil,short?["generation"] as? Int==1,let turned=short?["degrees"] as? Double,abs(turned-29.4)<0.1,
          dropped.evaluateScript("rawFusion.generation")?.toInt32()==2 else{
        throw LessonError.message("A short motion drop must hold the pose and a long one must start over.")
    }
    dropped.evaluateScript("""
    var saved={right:[0.3,0,0],up:[0,0.3,0],gravity:[0,0,1],target_sha256:'x'},grip=new Grip(saved);
    var edges={kept:grip.recenter([1,0,0,0],[0,0,1]),center:grip.point([1,0,0,0]),right:grip.point([Math.cos(.075),Math.sin(.075),0,0]),
      parallel:new Grip({right:[0.3,0,0],up:[0.3,0.01,0],gravity:[0,0,1]}).edges===null,
      turned:new Grip(saved).recenter([Math.SQRT1_2,Math.SQRT1_2,0,0],[0,0,1]),fresh:new Grip().edges===null};
    """)
    let edges=dropped.evaluateScript("edges")?.toDictionary() as? [String:Any]
    func near(_ value:Any?,_ expected:[Double])->Bool{(value as? [Double]).map{zip($0,expected).allSatisfy{abs($0-$1)<1e-6} && $0.count==2} ?? false}
    guard dropped.exception==nil,edges?["kept"] as? Bool==true,near(edges?["center"],[0.5,0.5]),near(edges?["right"],[0.75,0.5]),
          edges?["parallel"] as? Bool==true,edges?["turned"] as? Bool==false,edges?["fresh"] as? Bool==true else{
        throw LessonError.message("Saved grip edges must recenter with one pose and refuse a different hold.")
    }
    let warmup=try makeClosedCaseMotionContext()
    warmup.evaluateScript("""
    var seq=0,stamp=1000000;
    function sample(o,g,w){stamp+=5000;o.feed([++seq,11,stamp,stamp/1e6,...g.map(x=>Math.round(x*1e5))]);o.feed([++seq,12,stamp+1000,stamp/1e6,...w.map(x=>Math.round(x*1e5))]);}
    var seeded=new Orientation({bias:[0.5,0.7,-0.2],gravity:[1,0,0]});sample(seeded,[0,0,1],[0.5,0.7,-0.2]);
    var saved={ready:seeded.ready,used:seeded.seedUsed,measured:seeded.measured};
    for(let i=0;i<500;i++)sample(seeded,[0,0,1],[0.6,0.7,-0.2]);
    var nudged={x:seeded.bias[0],measured:seeded.measured};
    var fresh=new Orientation(),readyAt=null;
    for(let i=0;i<400&&readyAt===null;i++){const k=Math.sin(i*0.55)*0.5;sample(fresh,[0,0,1],[0.4+k,0.7-k,-0.2+k*.5]);if(fresh.ready)readyAt=i*0.005;}
    var first={readyAt,bias:fresh.bias,measured:fresh.measured};
    """)
    let seededOffset=warmup.evaluateScript("saved")?.toDictionary() as? [String:Any]
    let nudgedOffset=warmup.evaluateScript("nudged")?.toDictionary() as? [String:Any]
    let firstOffset=warmup.evaluateScript("first")?.toDictionary() as? [String:Any]
    guard warmup.exception==nil,seededOffset?["ready"] as? Bool==true,seededOffset?["used"] as? Bool==true,seededOffset?["measured"] as? Int==0,
          let nudgedX=nudgedOffset?["x"] as? Double,abs(nudgedX-0.55)<0.005,nudgedOffset?["measured"] as? Int==1,
          let readyAt=firstOffset?["readyAt"] as? Double,readyAt<1.5,let firstBias=firstOffset?["bias"] as? [Double],
          abs(firstBias[0]-0.4)<0.1,abs(firstBias[1]-0.7)<0.1,abs(firstBias[2]+0.2)<0.1,firstOffset?["measured"] as? Int==1 else{
        throw LessonError.message("A saved offset must apply at once, a first one must allow a hand-held hold, and later ones must move it gently.")
    }
    let firstRun=try ClosedCaseMotion.make();let setsDown=firstRun.needsFirstOffset
    firstRun.loadCalibration(["bias":[0.1,0.1,0.1]])
    guard setsDown,!firstRun.needsFirstOffset else{throw LessonError.message("Only a case with no saved offset should be set down first.")}
    guard !closedCaseUpright([0,0,1],closed:[0,0,1],held:nil),closedCaseUpright([1,0,0],closed:[0,0,1],held:nil),
          !closedCaseUpright([0.5,0,0.87],closed:[0,0,1],held:nil),closedCaseUpright([0.656,0,0.755],closed:[0,0,1],held:nil),closedCaseUpright([0.9,0.1,0.42],closed:[0.9,0.1,0.42],held:[1,0,0]),
          !closedCaseUpright([0,0,1],closed:[0,0,1],held:[1,0,0]) else{
        throw LessonError.message("Upright must follow a quarter turn from the closed pose or the pose of the saved edges.")
    }
    print("PASS: AirPods found by product ID with a plain reason for each failure, motion code in JavaScriptCore, known angular motion, a saved offset in any pose, a hand-held first offset, gentle re-measuring, upright from a quarter turn, bridge types and raw array conversion; no device or cursor operations, bounded helper log and newest-session pruning, the lid from paired in-case reports and from the lid broadcast, short-drop hold, long-drop restart and saved grip edges")
}

enum ClosedCaseStage:Equatable{case off,openLid,connecting,closeLid,settling,holding,calibrating,ready,pointing}

extension ClosedCaseStage{
    var setupLink:SetupLink{
        switch self{
        case .off:return .idle
        case .openLid:return .openLid
        case .connecting:return .connecting
        case .closeLid:return .closeLid
        case .settling:return .turnUpright
        case .holding:return .holdStill
        case .calibrating,.ready,.pointing:return .connected
        }
    }
}

final class ClosedCaseSession: NSObject {
    var onUpdate:((ClosedCaseSession)->Void)?
    var onPoint:((CGPoint)->Void)?
    // While set, the tap test counts taps instead of them clicking.
    enum TapOutcome{case click,rejected(String)}
    var tapTest:((TapOutcome)->Void)?{didSet{frontTapPair.reset()}}
    // While learning, taps teach the direction instead of clicking.
    private var tapLearner:ClosedCaseTapLearner?,onTapLearning:((ClosedCaseTapLearner.Event)->Void)?
    func learnTaps(_ handler:@escaping(ClosedCaseTapLearner.Event)->Void){
        var learner=ClosedCaseTapLearner()
        learner.trainsDoubleTaps=true
        tapLearner=learner;onTapLearning=handler;frontTapPair.reset()
        step(String(format:"double-tap training started at %.2f g",PointerExtras.frontTapFirmness))
    }
    func stopLearningTaps(){
        if tapLearner != nil{step("tap training stopped")}
        tapLearner=nil;onTapLearning=nil
    }
    var tapDirection:[Double]?{didSet{
        tapDetector.direction=tapDirection.flatMap{$0.count==3 ? SIMD3($0[0],$0[1],$0[2]):nil} ?? ClosedCaseTapDetector.tapDirection
        tapDetector.hasLearnedDirection=tapDirection?.count==3
        backTapDetector.direction = -tapDetector.direction
    }}
    var tapCadence:Double?{didSet{
        guard oldValue != tapCadence else{return}
        let interval=ClosedCaseTapTiming.interval(around:tapCadence)
        frontTapPair.reset();frontTapPair.interval=interval
        tapDetector.pairInterval=interval
        tapDetector.hasLearnedCadence=tapCadence != nil
    }}
    var onEnded:((String?)->Void)?
    var opensLidFirst=false
    private(set) var lostContact=false
    var isActive:Bool{preparing || helper?.isRunning == true  ||  bootstrap?.isRunning == true}
    var inputReady:Bool{connected && ProcessInfo.processInfo.systemUptime-lastHost<0.5}
    private(set) var calibrated=false
    var centerOnly:Bool{!calibrated && motion?.edgesWithoutCenter==true}
    var stage:ClosedCaseStage{
        if stopping || !isActive{return .off}
        if lidWatcher != nil{return .openLid}
        if !confirmed{return ready ? .closeLid:.connecting}
        // A first offset needs stillness, so the case is set down before it's turned.
        if motion?.needsFirstOffset==true{return .holding}
        guard held,turned else{return .settling}
        guard motion?.fusionReady==true else{return .holding}
        if !calibrated{return .calibrating}
        return enabled ? .pointing:.ready
    }
    // How far the first measure of the sensor has got: it fills while the case stays still and empties if it moves.
    var holdProgress:Double{stage == .holding ? motion?.settling?["progress"] as? Double ?? 0:0}
    var endReason:String?{stage == .off && !userEnded && endMessage != "已暂停" ? endMessage:nil}
    var homePhase:HomeControlPhase{
        switch stage {
        case .off:return .needsInputs
        case .openLid:return .closedCase(.openLid)
        case .connecting:return .connecting
        case .closeLid:return .closedCase(.closeLid)
        case .settling:return .closedCase(.turnUpright)
        case .holding:return .closedCase(.holdStill)
        case .calibrating:return .closedCase(centerOnly ? .recenter:.calibrate)
        case .ready:return hasPointed ? .paused(pauseReason):.ready
        case .pointing:return .running
        }
    }
    var onFrame:((MotionFrame)->Void)?
    private(set) var aimPoint=CGPoint(x:0.5,y:0.5)
    var screenIndex=0
    var captureFolder:URL?{capture?.deletingLastPathComponent()}
    private var afterEnd:[()->Void]=[]
    private var helper:Process?, bootstrap:Process?, log:FileHandle?, stream:FileHandle?
    private var capture:URL?, pending=Data(), timer:Timer?, motion:ClosedCaseMotion?
    private var connected=false, confirmed=false, ready=false, stopping=false, held=false
    private var enabled=false{didSet{if enabled != oldValue{CursorSize.shared.pointingChanged(enabled)}}}
    private var generation=0, lastStatus=0.0, lastHost=0.0, pressedAt=0.0, loggedReady=false
    private var shown:CGPoint?, lastGlide=0.0
    private var smooth=CGPoint(x:0.5,y:0.5), feedError:String?
    private var pointerFilter=ClosedCasePointerFilter()
    private var readStats=(count:0,total:0.0,longest:0.0,since:0.0)
    private var tapDetector:ClosedCaseTapDetector={
        var detector=ClosedCaseTapDetector();detector.pairInterval=ClosedCaseTapTiming.pairInterval;return detector
    }()
    private var frontTapPair=ClosedCaseDoubleTap<(point:CGPoint,impulse:SIMD3<Double>)>()
    private var recentPoints:[(t:Double,point:CGPoint)]=[],tapHold:CGPoint?
    // A tap on the back pushes the sensor the opposite way; it right-clicks. Taps from the other side
    // within echoGap of an accepted tap are the case rocking back, not a new tap.
    // Nearly every front tap also trips the back detector as the case rocks back, so a back tap waits
    // backWindow for a front impact: the earlier, firmer push decides.
    private var backTapDetector:ClosedCaseTapDetector={var d=ClosedCaseTapDetector();d.direction = -ClosedCaseTapDetector.tapDirection;d.alignmentNeeded=0.7;return d}()
    private var lastAcceptedTap:(impact:Double,back:Bool)?
    private var pendingBack:(since:Double,impact:Double,jolt:Double,repeated:Bool,host:Double)?
    private static let echoGap=0.35,backWindow=0.06
    private static let tapPairMovementLimit=0.035
    private var scrolling=false,scrollHold:CGPoint?,scrollRate=0.0,scrollCarry=0.0,lastScrollTick=0.0
    private var scrollTrigger:(time:Double,positive:Bool)?
    private var lastClick:(uptime:Double,position:CGPoint,count:Int64)?
    private var closedAt=0.0,startedAt=0.0,helperStartedAt=0.0,stoppedAt=0.0,busyRetries=0
    private var activity:NSObjectProtocol?
    private var savedMeasure=0,lastCalibrationSave=0.0
    private var closedGravity:[Double]?,heldGravity:[Double]?,uprightSince:Double?,turned=false
    private var cachedCalibration:[String:Any]?,cachedGrip:[String:Any]?,targetHash:String?
    private var silentOutput:PointerSilentOutput?
    private var pairedProductID:UInt16=0
    private var receivedOnlyAcceleration=false
    private var motionRecord:FileHandle?
    private var lastLease=0.0
    private var endMessage="已暂停"
    static let pointerSessions=airPointerDataFolder.appendingPathComponent("PointerSessions",isDirectory:true)
    static let keptSessions=10
    private var userEnded=false,hasPointed=false,pauseReason="已暂停"
    private var preparing=false,preparation=0,signalled=false
    private var lidWatcher:ClosedCaseLidWatcher?,lidTimeout:Timer?
    private let bluetooth=ClosedCaseBluetoothAccess()
    private var resumeAfterDrop=false
    var speed=1.0,clickSound=true
    var pointsWhenReady=false,usesNotch=false
    var centersItself:Bool{pointsWhenReady && centerOnly}
    var preparingConnection:Bool{preparing && lidWatcher==nil}
    private var settle:(stamp:Double,q:[Double])?
    private var calibrationURL:URL{
        airPointerDataFolder.appendingPathComponent("closed-case-sensor-calibration.json")
    }
    private var gripURL:URL{
        airPointerDataFolder.appendingPathComponent("closed-case-grip.json")
    }
    private var target:URL{ClosedCaseAirPods.targetURL}

    private func changed(){onUpdate?(self)}
    private func setAim(_ point:CGPoint){aimPoint=point}
    func confirmLidOpen(){
        guard preparing,lidWatcher != nil else{return}
        endLidWait();preparing=false;launch()
    }
    func confirmLidClosed(){guard helper?.isRunning == true,!confirmed,ready else{return};confirmClosed()}
    func applyCalibration(center:Pose,right:Pose,up:Pose) throws {
        guard confirmed,held,let motion else{throw LessonError.message("充电盒连接已断开。请重新连接，然后开盖。")}
        let resume=resumeAfterDrop;pause()
        if let error=motion.applyOverlayPoses(center:center,right:right,up:up){
            feedError=nil;motion.resetGrip()
            throw LessonError.message(error.isEmpty ? "校准未完成。请对准屏幕中央重试。":error)
        }
        finishCalibration(resume:resume);saveCalibration();saveGrip()
    }
    func applyCenter(_ center:Pose) throws -> Bool {
        guard confirmed,held,let motion else{throw LessonError.message("充电盒连接已断开。请重新连接，然后开盖。")}
        let resume=resumeAfterDrop;pause()
        guard let kept=motion.recenter(to:[center.w,center.x,center.y,center.z]) else{
            feedError=nil;motion.resetGrip(keepingEdges:true)
            throw LessonError.message("校准未完成。请对准屏幕中央重试。")
        }
        resumeAfterDrop=resume
        guard kept else{return false}
        finishCalibration(resume:resume)
        return true
    }
    private func finishCalibration(resume:Bool){
        calibrated=true;hasPointed=false;smooth=CGPoint(x:0.5,y:0.5);pointerFilter=ClosedCasePointerFilter();setAim(smooth)
        step("pointing")
        readStatus()
        if resume || pointsWhenReady{resumeAfterDrop=false;toggleCursor()}
    }
    private func centerHere(_ q:[Double]){
        guard let motion else{return}
        guard let kept=motion.recenter(to:q,force:true) else{
            feedError=nil;motion.resetGrip(keepingEdges:true);changed();return
        }
        if kept{finishCalibration(resume:false)}else{changed()}
    }
    func beginSession(){changed();if !isActive{start()}}
    func resumeCursor(){toggleCursor()}
    func recenter(){if calibrated && inputReady{let resume=enabled;setPose();if resume{toggleCursor()}}else{changed()}}
    func recalibrate(){pause();hasPointed=false;calibrated=false;motion?.resetGrip();changed()}
    func pause(_ reason:String="已暂停"){
        pauseReason=reason;enabled=false;resumeAfterDrop=false
        frontTapPair.reset();pendingBack=nil;tapHold=nil;scrollTrigger=nil
        changed()
    }
    func disconnect(then done:(()->Void)?=nil){
        if let done{if isActive{afterEnd.append(done)}else{done();return}}
        userEnded=true;stop()
    }
    func refreshDisplays(selecting index:Int) {
        screenIndex=index
    }
    private func fail(_ message:String){pause();feedError=message;stop()}
    private func resetFusion() throws {
        motion=try ClosedCaseMotion.make{ [weak self] error in self?.feedError=error }
        if let saved=cachedCalibration,
           let time=saved["updated_unix"] as? Double,
           (0..<7*86400).contains(Date().timeIntervalSince1970-time){
            motion?.loadCalibration(saved)
        }
        if let savedGrip=cachedGrip{motion?.loadGrip(savedGrip)}
        calibrated=false;generation=0;lastHost=0;pending=Data();smooth=CGPoint(x:0.5,y:0.5)
        receivedOnlyAcceleration=false
        pointerFilter=ClosedCasePointerFilter()
        setAim(smooth);feedError=nil;savedMeasure=0
    }
    private func saveCalibration(){
        guard let motion,motion.measured>savedMeasure,let values=motion.calibrationValues,let targetHash else{return}
        var saved=values;saved["target_sha256"]=targetHash;saved["updated_unix"]=Date().timeIntervalSince1970
        cachedCalibration=saved;savedMeasure=motion.measured;lastCalibrationSave=ProcessInfo.processInfo.systemUptime
        saveClosedCaseJSON(saved,to:calibrationURL){[weak self] message in try? self?.log?.write(contentsOf:Data((message+"\n").utf8))}
    }
    private func saveGrip(){
        guard let targetHash,let edges=motion?.gripEdges,edges["right"] != nil else{return}
        var saved=edges;saved["target_sha256"]=targetHash;saved["updated_unix"]=Date().timeIntervalSince1970
        cachedGrip=saved;saveClosedCaseJSON(saved,to:gripURL){[weak self] message in try? self?.log?.write(contentsOf:Data((message+"\n").utf8))}
    }
    private func confirmClosed(){
        guard !confirmed,ready,let capture else{return}
        do{
            closedAt=ProcessInfo.processInfo.systemUptime
            try Data("closed_confirmed\n".utf8).write(to:capture.appendingPathComponent("phase.txt"),options:.atomic)
            step("lid closed");confirmed=true;ready=false
            motion?.resetGrip(keepingEdges:true);calibrated=false;smooth=CGPoint(x:0.5,y:0.5);setAim(smooth)
            turned=false;uprightSince=nil;settle=nil
            closedGravity=motion?.accelVector
            heldGravity=motion?.gripGravity
            pointerFilter=ClosedCasePointerFilter()
        }catch{fail(error.localizedDescription)}
    }
    private func start(){
        guard !preparing else{return}
        preparing=true;preparation+=1;userEnded=false;lostContact=false;feedError=nil;endMessage="已暂停";pressedAt=ProcessInfo.processInfo.systemUptime;loggedReady=false;busyRetries=0
        guard !AudioOutputGuard.isRecording else{finished(AudioOutputGuard.recordingMessage);return}
        if clickSound{_=TapClickSound.shared}
        changed()
        let token=preparation
        bluetooth.request{[weak self] allowed in
            guard let self,self.preparing,self.preparation==token else{return}
            guard allowed else{
                if let url=ClosedCaseBluetoothAccess.settings{NSWorkspace.shared.open(url)}
                self.finished(ClosedCaseAirPods.bluetoothDenied);return
            }
            ClosedCaseAirPods.survey{[weak self] survey in
                guard let self,self.preparing,self.preparation==token else{return}
                let choice=ClosedCaseAirPods.choose(survey,saved:ClosedCaseAirPods.saved)
                guard case .chosen(let pair)=choice else{self.finished(choice.failure ?? "");return}
                self.pairedProductID=pair.productID
                do{try ClosedCaseAirPods.save(pair)}catch{self.finished("AirPalm 无法保存所选 AirPods，请重新连接。");return}
                loadClosedCaseCalibration(from:self.calibrationURL,grip:self.gripURL,target:self.target){[weak self] hash,saved,grip in
                    guard let self,self.preparing,self.preparation==token else{return}
                    self.targetHash=hash;self.cachedCalibration=saved;self.cachedGrip=grip
                    if pair.connected && !self.opensLidFirst{self.preparing=false;self.launch()}else{self.waitForLid(pair,token:token)}
                }
            }
        }
    }
    private func waitForLid(_ pair:ClosedCaseAirPods,token:Int){
        let watcher=ClosedCaseLidWatcher(pair:pair){[weak self] in
            guard let self,self.preparing,self.preparation==token else{return}
            self.confirmLidOpen()
        }
        lidWatcher=watcher;watcher.start()
        lidTimeout=Timer.scheduledTimer(withTimeInterval:120,repeats:false){[weak self] _ in
            guard let self,self.preparing,self.preparation==token else{return}
            self.endLidWait();self.finished("等待开盖已超时。准备好后请重新连接。")
        }
        changed()
    }
    private func endLidWait(){lidTimeout?.invalidate();lidTimeout=nil;lidWatcher?.stop();lidWatcher=nil}
    private func launch(){
        guard !AudioOutputGuard.isRecording else{finished(AudioOutputGuard.recordingMessage);return}
        guard let restore=Bundle.main.url(forResource:"ClosedCaseRestore",withExtension:"bin") else{
            finished("此版本缺少 AirPods 连接组件。");return
        }
        do{
            try resetFusion();confirmed=false;connected=false;ready=false;stopping=false;closedAt=0;stoppedAt=0;userEnded=false;hasPointed=false;pause()
            startedAt=ProcessInfo.processInfo.systemUptime
            if let activity{ProcessInfo.processInfo.endActivity(activity)}
            activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep,.latencyCritical],reason:"接收 AirPods 光标运动数据")
            let root=Self.pointerSessions
            pruneClosedCaseSessions(in:root,keeping:Self.keptSessions-1)
            let folder=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            capture=folder.appendingPathComponent("recording",isDirectory:true)
            lastLease=0;endMessage="已暂停";try renewSessionLease()
            if let address=try? String(contentsOf:target,encoding:.utf8){
                silentOutput=PointerSilentOutput(targetAddress:address)
            }
            log=try closedCaseAppendingHandle(folder.appendingPathComponent("native.log"))
            motionRecord=UserDefaults.standard.bool(forKey:"recordMotion") ? try? closedCaseAppendingHandle(folder.appendingPathComponent("motion-rows.csv")):nil
            step("connect pressed",at:pressedAt);step("restore started")
            AudioOutputGuard.shared.sessionStarted(target:ClosedCaseAirPods.saved)
            let process=Process();bootstrap=process;process.executableURL=restore;process.arguments=[target.path]
            process.standardOutput=log;process.standardError=log
            process.terminationHandler={ [weak self] process in DispatchQueue.main.async{
                guard let self,self.bootstrap === process else{return};self.bootstrap=nil
                if self.stopping{self.finished(self.feedError ?? "已停止。请重新打开盒盖。");return}
                if process.terminationStatus==0{self.launchHelper()}else{self.finished(ClosedCaseAirPods.restoreFailure(process.terminationStatus))}
            }}
            try process.run()
            scheduleTick(interval:0.05)
            changed()
        }catch{finished(error.localizedDescription)}
    }
    private func launchHelper(){
        guard !AudioOutputGuard.isRecording else{finished(AudioOutputGuard.recordingMessage);return}
        guard let executable=Bundle.main.url(forResource:"ClosedCaseMotion",withExtension:"bin"),let capture else{
            finished("缺少合盒运动组件。");return
        }
        let process=Process();helper=process;process.executableURL=executable
        process.arguments=[target.path,"--pointer-session",capture.path]
        switch pairedProductID {
        case 0x2030,0x2032:process.arguments?.append("--airpods5-wireless-case")
        case 0x2036,0x2037:process.arguments?.append("--airpods5-usb-c-case")
        default:break
        }
        var errorPipe:Pipe?
        let motionPipe=Pipe();stream=motionPipe.fileHandleForReading
        let flags=fcntl(motionPipe.fileHandleForReading.fileDescriptor,F_GETFL)
        guard flags>=0,fcntl(motionPipe.fileHandleForReading.fileDescriptor,F_SETFL,flags|O_NONBLOCK)==0 else{finished("无法建立运动数据连接。");return}
        process.standardOutput=motionPipe
        if let helperLog=try? ClosedCaseHelperLog(folder:capture.deletingLastPathComponent()){
            let errors=Pipe();errorPipe=errors;helperLog.attach(errors);process.standardError=errors
        }else{process.standardError=FileHandle.nullDevice}
        process.terminationHandler={ [weak self] process in DispatchQueue.main.async{
            guard let self,self.helper === process else{return};self.readStatus()
            let status=process.terminationReason == .exit ? process.terminationStatus:nil
            if status==25,!self.stopping,self.busyRetries<3{
                self.busyRetries+=1;self.helper=nil;self.preparing=true;let token=self.preparation
                DispatchQueue.main.asyncAfter(deadline:.now()+1.5){ [weak self] in
                    guard let self,self.preparing,self.preparation==token else{return}
                    self.preparing=false;self.launch()
                }
                return
            }
            self.lostContact = !self.userEnded && self.hasPointed && ClosedCaseAirPods.lostContact(status)
            let missingGyro = status == 30 && self.receivedOnlyAcceleration
                ? "AirPods 已连接，但本次只收到加速度数据，缺少旋转数据，无法合盒控制光标。"
                : nil
            self.finished(missingGyro ?? ClosedCaseAirPods.helperFailure(status,stopping:self.stopping) ?? self.feedError ??
                (self.stopping ? "已暂停":"AirPods 已断开。请重新连接，然后开盖。"))
        }}
        do{
            helperStartedAt=ProcessInfo.processInfo.systemUptime
            try process.run()
            try? motionPipe.fileHandleForWriting.close();try? errorPipe?.fileHandleForWriting.close()
            scheduleTick(interval:0.005)
        }catch{try? errorPipe?.fileHandleForWriting.close();finished(error.localizedDescription)}
    }
    private func scheduleTick(interval:TimeInterval){
        timer?.invalidate()
        let next=Timer(timeInterval:interval,repeats:true){[weak self] _ in self?.tick()}
        RunLoop.main.add(next,forMode:.common);timer=next
    }
    private func tick(){
        let now=ProcessInfo.processInfo.systemUptime
        if isActive && !stopping{do{try renewSessionLease()}catch{fail("无法维持光标控制连接。");return}}
        if bootstrap?.isRunning == true && now-startedAt>30{feedError="AirPods 未能连接。请开盖，取出一只耳机唤醒后再连接。";stop();return}
        if !stopping && helper?.isRunning == true && !confirmed && lastHost==0 && now-helperStartedAt>20{
            fail("没有收到新的运动数据。请开盖，取出一只耳机唤醒后再连接。");return
        }
        if stopping && stoppedAt>0 && now-stoppedAt>3{if !signalled{signalled=true;helper?.terminate()};return}
        if now-lastStatus>0.2{lastStatus=now;readStatus()}
        if !stopping && helper?.isRunning == true{readMotion()}
        glideCursor(now)
        tickScroll(now)
        decidePendingBack(now)
        if enabled && closedCaseShouldPause(motionAge:now-lastHost){
            pause("充电盒运动数据中断。数据恢复后会继续控制光标。");resumeAfterDrop=true
        }
        if resumeAfterDrop && !enabled && calibrated && connected && now-lastHost<0.25{resumeAfterDrop=false;toggleCursor()}
        if feedError != nil  &&  !stopping{stop()}
    }
    func step(_ name:String,at time:Double=ProcessInfo.processInfo.systemUptime){
        try? log?.write(contentsOf:Data(String(format:"STEP %@ uptime=%.3f\n",name,time).utf8))
    }
    private func renewSessionLease() throws{
        guard let capture else{return}
        let now=ProcessInfo.processInfo.systemUptime
        guard now-lastLease>=1 else{return}
        try Data(String(format:"%.6f\n",now).utf8).write(to:capture.deletingLastPathComponent().appendingPathComponent("app-lease.txt"),options:.atomic)
        lastLease=now
    }
    private func readStatus(){
        guard let capture,let data=try? Data(contentsOf:capture.appendingPathComponent("status.json")),
              let state=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let cs=state["case_snapshot"] as? [String:Any],let sensors=state["sensors"] as? [[String:Any]] else{return}
        let age=Date().timeIntervalSince1970-(state["updated_unix"] as? Double ?? 0)
        let sensorAges=sensors.map{$0["age_seconds"] as? Double ?? 100}
        receivedOnlyAcceleration=sensorAges.count==2 && sensorAges[0]>=0 && sensorAges[1]<0
        connected=closedCaseConnectionFresh(reportAge:age,sensorAges:sensorAges,motionAge:ProcessInfo.processInfo.systemUptime-lastHost)
        if connected && !stopping{silentOutput?.refresh()}
        ready = !stopping && !confirmed && connected && (state["open_baseline_verified"] as? Bool == true) &&
            (cs["root_identity_verified"] as? Bool == true)
        if ready && !loggedReady{loggedReady=true;step("close lid shown")}
        if ready,helper?.isRunning == true,closedCaseLidClosed(closedCaseInCaseReports(state["earbud_state_events"])){
            confirmClosed()
        }
        if !stopping && confirmed{
            held=cs["case_identity_verified"] as? Bool == true || (connected && ProcessInfo.processInfo.systemUptime-closedAt>=2)
        }
        if let error=cs["error"] as? String,!error.isEmpty,feedError==nil{
            try? log?.write(contentsOf:Data("helper error: \(error)\n".utf8))
            feedError="充电盒不再响应。请重新连接，然后开盖。"
        }
        changed()
    }
    private func readMotion(){
        guard let motion else{return}
        let readAt=ProcessInfo.processInfo.systemUptime
        do{
            guard let stream,let fresh=try readClosedCaseMotionPipe(stream),!fresh.isEmpty else{return}
            try? motionRecord?.write(contentsOf:fresh)
            pending.append(fresh);guard pending.count<=65536 else{throw LessonError.message("运动数据处理滞后。")}
            var rows=[[Double]]()
            while let end=pending.firstIndex(of:10){
                let line=pending.prefix(upTo:end);pending.removeSubrange(...end)
                guard let text=String(data:line,encoding:.utf8) else{throw LessonError.message("运动数据格式无效。")}
                let values=text.split(separator:",").compactMap{Double($0)}
                guard values.count==7,values.allSatisfy(\.isFinite) else{throw LessonError.message("运动数据格式无效。")}
                rows.append(values)
            }
            guard !rows.isEmpty else{return}
            defer{noteRead(from:readAt)}
            if readAt-lastHost>=0.25{frontTapPair.reset();scrollTrigger=nil}
            let frontTapFirmness=PointerExtras.frontTapFirmness
            let controlClick=enabled && calibrated && tapTest==nil && CGEventSource.flagsState(.combinedSessionState).contains(.maskControl)
            if controlClick{frontTapPair.reset()}
            tapDetector.joltThreshold=frontTapFirmness
            tapDetector.pairInterval=controlClick ? nil:frontTapPair.interval
            tapLearner?.joltThreshold=frontTapFirmness
            let tapEvents=tapLearner==nil && enabled && calibrated ? tapDetector.feed(rows):tapDetector.reset()
            for event in tapLearner?.feed(rows) ?? []{
                if case .tap=event,clickSound{TapClickSound.shared.play()}
                try? log?.write(contentsOf:Data("TAPLEARN \(event)\n".utf8))
                if case .finished=event{tapLearner=nil}else if case .failed=event{tapLearner=nil}
                onTapLearning?(event)
            }
            for note in tapDetector.ignored{try? log?.write(contentsOf:Data("tap: \(note)\n".utf8));tapTest?(.rejected(note))}
            tapDetector.ignored=[]
            // Ahead of the orientation code, which can take tens of milliseconds now and then.
            // Back taps (right-click) come from a second detector looking for the opposite push.
            let backOn=tapLearner==nil && tapTest==nil && enabled && calibrated && PointerExtras.backTapRightClick
            let backEvents=backOn ? backTapDetector.feed(rows):backTapDetector.reset()
            // Why a back push didn't count, so a missed back tap can be read in the session log.
            for note in backTapDetector.ignored{logTap("back: \(note)")}
            backTapDetector.ignored=[]
            if !backOn{pendingBack=nil}
            for event in backEvents{
                switch event{
                case .release:if lastAcceptedTap?.back == true{tapHold=nil}
                case .tap(let since,let impact,let jolt,let repeated,_):
                    if let last=lastAcceptedTap,!last.back,abs(impact-last.impact)<Self.echoGap{
                        logTap(String(format:"ignored back push at %.2f (%.2f g), rebound of the front tap",since,jolt));continue
                    }
                    pendingBack=(since,impact,jolt,repeated,ProcessInfo.processInfo.systemUptime)
                }
            }
            for event in tapEvents{
                switch event{
                case .release:if lastAcceptedTap?.back != true{tapHold=nil}
                case .tap(let since,let impact,let jolt,let repeated,let impulse):
                    if let p=pendingBack,abs(p.impact-impact)<Self.echoGap{
                        pendingBack=nil
                        // A back tap held against the palm bounces forward almost as hard, so the earlier back push wins
                        // unless the front one is clearly (1.6x) firmer.
                        if p.impact<impact-0.002,p.jolt*1.6>=jolt,p.jolt>=PointerExtras.backTapFirmness{
                            acceptTap(since:p.since,impact:p.impact,jolt:p.jolt,repeated:p.repeated,back:true,note:String(format:", front push %.2f g came after",jolt))
                            continue
                        }
                        logTap(String(format:"ignored back push at %.2f (%.2f g), the front push (%.2f g) %@",p.since,p.jolt,jolt,p.impact<impact ? "was firmer":"came first"))
                    }
                    if let last=lastAcceptedTap,last.back,abs(impact-last.impact)<Self.echoGap{
                        logTap(String(format:"ignored front push at %.2f (%.2f g), rebound of the back tap",since,jolt));continue
                    }
                    acceptTap(since:since,impact:impact,jolt:jolt,repeated:repeated,back:false,impulse:impulse,controlClick:controlClick,
                              note:String(format:", %.1f ms reading",1e3*(ProcessInfo.processInfo.systemUptime-readAt)))
                }
            }
            guard let result=motion.feed(rows),
                  let gyro=result["gyro"] as? [String:Any],let accel=result["accel"] as? [String:Any],
                  let host=gyro["host"] as? Double,let stamp=gyro["stamp"] as? Double,
                  let accelHost=accel["host"] as? Double else{return}
            let nextGeneration=result["generation"] as? Int ?? 0
            if let measured=result["measured"] as? Int,measured>savedMeasure,
               savedMeasure==0 || ProcessInfo.processInfo.systemUptime-lastCalibrationSave>30{saveCalibration()}
            // The turn counts from where the case was set down. A table can match the saved grip's tilt,
            // so that shortcut is off and the case has to really move.
            if motion.needsFirstOffset{closedGravity=nil;heldGravity=nil;uprightSince=nil}
            else if confirmed,!turned,let g=result["g"] as? [Double],g.count==3 {
                if closedGravity==nil{closedGravity=g}
                if let closedGravity,closedCaseUpright(g,closed:closedGravity,held:heldGravity){
                    if uprightSince==nil{uprightSince=stamp}
                    if let uprightSince,stamp-uprightSince>=250000{turned=true}
                }else{uprightSince=nil}
            }
            if nextGeneration != generation{
                let resume=enabled || resumeAfterDrop
                motion.resetGrip(keepingEdges:true)
                generation=nextGeneration;calibrated=false;pause();resumeAfterDrop=resume
                smooth=CGPoint(x:0.5,y:0.5);setAim(smooth)
                pointerFilter=ClosedCasePointerFilter();recentPoints=[];tapHold=nil;settle=nil
            }
            guard host>lastHost,abs(host-accelHost)<0.25 else{return}
            lastHost=host
            if !calibrated,confirmed,held,turned,result["ready"] as? Bool==true,let q=result["q"] as? [Double],q.count==4 {
                onFrame?(MotionFrame(t:host,pose:Pose(w:q[0],x:q[1],y:q[2],z:q[3])))
            }
            if pointsWhenReady,!calibrated,confirmed,held,turned,result["ready"] as? Bool==true,result["edges"] as? Bool==true,
               let q=result["q"] as? [Double],q.count==4 {
                var d=0.0;if let settle{for i in 0..<4{d+=q[i]*settle.q[i]}}
                if let settle,2*acos(min(1,abs(d)))*180/Double.pi<2.5 {
                    if stamp-settle.stamp>=400000{self.settle=nil;centerHere(q)}
                }else{settle=(stamp,q)}
            }
            if frontTapPair.expire(at:stamp*1e-6){
                logTap("second tap missing")
                tapTest?(.rejected("second tap missing"))
            }
            guard calibrated,let point=result["point"] as? [Double],point.count==2,point.allSatisfy(\.isFinite) else{return}
            let aim=pointerAim(point,speed:speed)
            updateScroll(result["roll"] as? Double,at:host)
            if let tapHold{smooth=tapHold}else if let scrollHold{smooth=scrollHold}else{
                smooth=pointerFilter.feed(aim,at:stamp*1e-6)
                recentPoints.append((stamp*1e-6,smooth));while let first=recentPoints.first,stamp*1e-6-first.t>0.5{recentPoints.removeFirst()}
            }
            if let first=frontTapPair.first,stamp*1e-6-first.time>ClosedCaseTapTiming.settleAfterFirst,
               hypot(smooth.x-first.value.point.x,smooth.y-first.value.point.y)>Self.tapPairMovementLimit{
                frontTapPair.reset()
                logTap("double tap canceled by pointer movement")
                tapTest?(.rejected("double tap canceled by pointer movement"))
            }
            setAim(smooth);onPoint?(smooth)
            // The cursor is now moved by glideCursor() on every tick, not once per Bluetooth batch.
        }catch{fail(error.localizedDescription)}
    }
    // How long a read of motion holds up the main run loop, for the session log.
    private func noteRead(from start:Double){
        let now=ProcessInfo.processInfo.systemUptime
        readStats.count+=1;readStats.total+=now-start;readStats.longest=max(readStats.longest,now-start)
        if now-readStats.since>=10{
            try? log?.write(contentsOf:Data(String(format:"READS %d, mean %.1f ms, longest %.1f ms\n",readStats.count,1e3*readStats.total/Double(readStats.count),1e3*readStats.longest).utf8))
            readStats=(0,0,0,now)
        }
    }
    func noteTapTest(_ text:String){
        try? log?.write(contentsOf:Data(String(format:"TAPTEST %@ uptime=%.3f\n",text,ProcessInfo.processInfo.systemUptime).utf8))
    }
    private func setPose(){
        guard connected,confirmed,let motion,motion.fusionReady else{return}
        pause()
        _=motion.run("rawGrip.center=[...rawFusion.q]")
        if motion.lastException != nil{feedError=nil;return}
        smooth=CGPoint(x:0.5,y:0.5);pointerFilter=ClosedCasePointerFilter();setAim(smooth);readStatus()
        saveCalibration()
    }
    private func toggleCursor(){
        if enabled{pause();return}
        guard calibrated,connected,ProcessInfo.processInfo.systemUptime-lastHost<0.25 else{return}
        guard AXIsProcessTrusted() else{
            AccessibilityGuide.shared.open();return
        }
        enabled=true;hasPointed=true;resumeAfterDrop=false;if clickSound{TapClickSound.shared.start()}
        changed()
    }
    private func pointerBounds()->CGRect?{
        guard AXIsProcessTrusted(),NSScreen.screens.indices.contains(screenIndex),
              let number=NSScreen.screens[screenIndex].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else{return nil}
        return CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
    }
    private func logTap(_ text:String){try? log?.write(contentsOf:Data("tap: \(text)\n".utf8))}
    private func acceptTap(since:Double,impact:Double,jolt:Double,repeated:Bool,back:Bool,
                           impulse:SIMD3<Double> = .zero,controlClick:Bool=false,note:String){
        guard enabled,!scrolling else{return}
        // Remember even the first front tap so its bounce cannot become a right-click.
        lastAcceptedTap=(impact,back)
        let at=recentPoints.last{$0.t<since}?.point ?? smooth
        let right=back || controlClick
        let clickPoint:CGPoint
        if right{frontTapPair.reset();clickPoint=at}
        else{
            let fast=impact-(frontTapPair.first?.time ?? impact)<ClosedCaseTapTiming.fastPairBoundary
            switch frontTapPair.add((at,impulse),at:impact,compatible:{
                ClosedCaseTapTiming.matchesFirst($1.impulse,first:$0.impulse,fast:fast)
            }){
            case .waiting:logTap(String(format:"first front tap at %.2f, jolt %.3f g",impact,jolt));return
            case .ignored:return
            case .confirmed(let first):clickPoint=first.point
            }
        }
        tapHold=clickPoint
        if let tapTest{tapTest(.click)}else if !postClick(clickPoint,right:right){
            logTap("recognized gesture, mouse event could not be posted")
            return
        }
        if clickSound{TapClickSound.shared.play()}
        logTap(String(format:"%@click at %.2f, jolt %.3f g%@%@",right ? (back ? "right (back tap) ":"right (control) "):"double tap ",since,jolt,repeated ? ", repeat":"",note))
    }
    // A back tap with no front push inside backWindow is a real back tap, if it's firm enough.
    private func decidePendingBack(_ now:Double){
        guard let p=pendingBack,now-p.host>=Self.backWindow else{return}
        pendingBack=nil
        guard p.jolt>=PointerExtras.backTapFirmness else{
            logTap(String(format:"ignored back push at %.2f, %.2f g is under the back-tap firmness %.2f g",p.since,p.jolt,PointerExtras.backTapFirmness));return
        }
        acceptTap(since:p.since,impact:p.impact,jolt:p.jolt,repeated:p.repeated,back:true,note:"")
    }
    // Twist-to-scroll. A sustained twist past twistStart holds the pointer still and scrolls,
    // faster the further the twist; back inside twistStart-5 it stops and pointing resumes.
    private func updateScroll(_ roll:Double?,at now:Double){
        guard PointerExtras.twistScroll,enabled,tapHold==nil,let roll,roll.isFinite else{endScroll();return}
        let start=PointerExtras.twistStart,stop=start-5,size=abs(roll)
        if !scrolling{
            guard size>=start,frontTapPair.first==nil else{scrollTrigger=nil;return}
            let positive=roll>0
            guard let trigger=scrollTrigger,trigger.positive==positive else{scrollTrigger=(now,positive);return}
            guard now-trigger.time>=0.12 else{return}
            scrollTrigger=nil
            scrolling=true;scrollHold=smooth;scrollCarry=0
            try? log?.write(contentsOf:Data(String(format:"scroll: started at %.0f° twist\n",roll).utf8))
        }else if size<stop{endScroll();return}
        // Pixels per second: 25 per degree past the stop edge, times the speed setting.
        let sign:Double=(roll>0) != PointerExtras.scrollReverse ? -1:1
        scrollRate=sign*25*(size-stop)*PointerExtras.scrollSpeed
    }
    private func endScroll(){
        scrollTrigger=nil
        guard scrolling else{return}
        scrolling=false;scrollHold=nil;scrollRate=0;scrollCarry=0
        pointerFilter=ClosedCasePointerFilter()
        try? log?.write(contentsOf:Data("scroll: ended\n".utf8))
    }
    private func tickScroll(_ now:Double){
        let dt=lastScrollTick>0 ? min(0.05,max(0,now-lastScrollTick)):0;lastScrollTick=now
        guard scrolling else{return}
        guard enabled,now-lastHost<0.25 else{endScroll();return}
        scrollCarry+=scrollRate*dt
        let pixels=scrollCarry.rounded(.towardZero)
        guard abs(pixels)>=1,let event=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:Int32(pixels),wheel2:0,wheel3:0) else{return}
        scrollCarry-=pixels;event.post(tap:.cghidEventTap)
    }
    // Eases the shown cursor toward the filtered target every tick, so motion that arrives in
    // Bluetooth bursts glides instead of jumping. Time constant: `defaults write local.airpalm glideTime` (seconds).
    private func glideCursor(_ now:Double){
        let dt=lastGlide>0 ? min(0.05,max(0,now-lastGlide)):0.005;lastGlide=now
        guard enabled,now-lastHost<0.25 else{shown=nil;return}
        let tau=ClosedCasePointerFilter.tuning("glideTime",0.03,0...0.2)
        let k=tau<=0 ? 1:1-exp(-dt/tau)
        let from=shown ?? smooth
        let next=CGPoint(x:from.x+(smooth.x-from.x)*k,y:from.y+(smooth.y-from.y)*k)
        let moved=shown.map{hypot($0.x-next.x,$0.y-next.y)} ?? 1
        shown=next
        if moved>0.00003{postCursor(next)}
    }
    private func postCursor(_ point:CGPoint?=nil){
        guard let bounds=pointerBounds(),
              let event=CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:screenPoint(point ?? smooth,bounds:bounds),mouseButton:.left) else{pause();return}
        event.post(tap:.cghidEventTap)
    }
    private func postClick(_ point:CGPoint,right:Bool=false)->Bool{
        guard let bounds=pointerBounds() else{pause();return false}
        let position=screenPoint(point,bounds:bounds),now=ProcessInfo.processInfo.systemUptime
        if right{
            // Right-click, from a back tap or Control + tap.
            guard let down=CGEvent(mouseEventSource:nil,mouseType:.rightMouseDown,mouseCursorPosition:position,mouseButton:.right),
                  let up=CGEvent(mouseEventSource:nil,mouseType:.rightMouseUp,mouseCursorPosition:position,mouseButton:.right) else{return false}
            down.flags=[];up.flags=[]
            down.post(tap:.cghidEventTap);up.post(tap:.cghidEventTap);lastClick=nil;return true
        }
        let count=lastClick.map{now-$0.uptime<NSEvent.doubleClickInterval && hypot($0.position.x-position.x,$0.position.y-position.y)<8 ? $0.count+1:1} ?? 1
        guard let down=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:position,mouseButton:.left),
              let up=CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:position,mouseButton:.left) else{return false}
        down.setIntegerValueField(.mouseEventClickState,value:count);up.setIntegerValueField(.mouseEventClickState,value:count)
        down.post(tap:.cghidEventTap);up.post(tap:.cghidEventTap);lastClick=(now,position,count)
        return true
    }
    func stop(){
        silentOutput?.stop();silentOutput=nil;TapClickSound.shared.stop()
        pause();if !stopping{stoppedAt=ProcessInfo.processInfo.systemUptime;step("disconnect pressed")};stopping=true;ready=false
        endMessage="已暂停";changed()
        if let capture{try? Data("stop\n".utf8).write(to:capture.appendingPathComponent("phase.txt"),options:.atomic)}
        if bootstrap?.isRunning == true{bootstrap?.terminate();return}
        if helper?.isRunning != true{finished(feedError ?? "已停止。请重新打开盒盖。")}
    }
    private func finished(_ message:String){
        step("session ended");endMessage=message;preparing=false;signalled=false;endLidWait()
        silentOutput?.stop();silentOutput=nil;TapClickSound.shared.stop();AudioOutputGuard.shared.sessionEnded()
        pause();timer?.invalidate();timer=nil;try? stream?.close();stream=nil;try? log?.close();log=nil;try? motionRecord?.close();motionRecord=nil
        if let activity{ProcessInfo.processInfo.endActivity(activity)};activity=nil
        helper=nil;bootstrap=nil;connected=false;ready=false;stopping=false;confirmed=false;held=false
        changed();onEnded?(endReason)
        let done=afterEnd;afterEnd=[];for action in done{action()}
    }
    func shutdown(){
        userEnded=true;stop();let deadline=Date().addingTimeInterval(7)
        while helper?.isRunning == true && deadline.timeIntervalSinceNow>0{RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        if helper?.isRunning == true{helper?.terminate()}
    }
}
