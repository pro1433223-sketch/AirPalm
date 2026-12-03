import Foundation
import CoreBluetooth

let airPointerDataFolder=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
    .appendingPathComponent("AirPalm",isDirectory:true)

// The AirPods the closed-case pointer connects to, found among this Mac's paired devices by
// Apple's vendor and product IDs rather than by name. The address stays in Application Support
// and never goes into a log.
struct ClosedCaseAirPods:Equatable {
    let name:String,model:String,address:String,connected:Bool
    // Apple's product ID, which the lid broadcast also carries.
    var productID:UInt16=0
    var title:String{name.localizedCaseInsensitiveContains(model) ? name:"\(name) · \(model)"}
    // Tested with AirPods Pro 3 and AirPods Pro 2 (USB-C). The others have the gyroscope pointing needs (it's
    // there for head tracking) but are untested: their cases may treat the lid-closed requests differently.
    // AirPods 1 and 2 have no gyroscope, and AirPods Max have no case, so they're left out.
    static let models=["0x2024":"AirPods Pro 2","0x2027":"AirPods Pro 3",
                       "0x2014":"AirPods Pro 2（Lightning 充电盒，实验支持）","0x200e":"AirPods Pro（实验支持）",
                       "0x2013":"AirPods 3（实验支持）","0x2019":"AirPods 4（实验支持）","0x201b":"AirPods 4（主动降噪版，实验支持）",
                       // B868m and B868e product IDs. Pairing and case streaming are separate capabilities.
                       "0x2030":"AirPods 5（无线充电盒版，实验支持）",
                       "0x2032":"AirPods 5（无线充电盒版，实验支持）",
                       "0x2036":"AirPods 5（USB-C 充电盒版，实验支持）",
                       "0x2037":"AirPods 5（USB-C 充电盒版，实验支持）"]
    static let airPods5Products:Set<UInt16>=[0x2030,0x2032,0x2036,0x2037]
    static let tested:Set<UInt16>=[0x2024,0x2027]
    static let targetURL=airPointerDataFolder.appendingPathComponent("closed-case-target.txt")

    enum Choice:Equatable {
        case chosen(ClosedCaseAirPods),missing,several,bluetoothOff,unreadable
        var failure:String? {
            switch self {
            case .chosen:return nil
            case .missing:return "这台 Mac 尚未配对兼容的 AirPods。请到「系统设置 → 蓝牙」配对，再重新连接。"
            case .several:return "这台 Mac 已配对多副兼容的 AirPods。请在设置里选定耳机，再重新连接。"
            case .bluetoothOff:return "蓝牙已关闭。请在控制中心开启蓝牙，再重新连接。"
            case .unreadable:return "AirPalm 无法读取这台 Mac 的蓝牙设备，请重新连接。"
            }
        }
    }
    struct Survey{let poweredOn:Bool,pairs:[ClosedCaseAirPods]}

    static func normalized(_ address:String)->String {
        address.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:"-",with:":").uppercased()
    }
    // `system_profiler SPBluetoothDataType -json`, connected pairs first. Same-named entries
    // without a product ID (the case's own radio, for one) are left out.
    static func parse(_ data:Data)->Survey? {
        guard let root=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let info=(root["SPBluetoothDataType"] as? [[String:Any]])?.first else{return nil}
        let state=(info["controller_properties"] as? [String:Any])?["controller_state"] as? String
        var pairs:[ClosedCaseAirPods]=[],seen=Set<String>()
        for (key,connected) in [("device_connected",true),("device_not_connected",false)] {
            for entry in info[key] as? [[String:Any]] ?? [] {
                for (name,value) in entry {
                    guard let device=value as? [String:Any],(device["device_vendorID"] as? String)?.lowercased()=="0x004c",
                          let product=(device["device_productID"] as? String)?.lowercased(),let model=models[product],
                          let address=(device["device_address"] as? String).map(normalized),
                          address.range(of:"^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$",options:.regularExpression) != nil,
                          seen.insert(address).inserted else{continue}
                    pairs.append(ClosedCaseAirPods(name:name,model:model,address:address,connected:connected,productID:UInt16(product.dropFirst(2),radix:16) ?? 0))
                }
            }
        }
        return Survey(poweredOn:state != "attrib_off",pairs:pairs)
    }
    // The saved pair while it's still paired; otherwise the only pair, or the only connected one.
    static func choose(_ survey:Survey?,saved:String?)->Choice {
        guard let survey else{return .unreadable}
        guard survey.poweredOn else{return .bluetoothOff}
        if let saved=saved.map(normalized),let pair=survey.pairs.first(where:{$0.address==saved}){return .chosen(pair)}
        if survey.pairs.count==1{return .chosen(survey.pairs[0])}
        let connected=survey.pairs.filter(\.connected)
        if connected.count==1{return .chosen(connected[0])}
        return survey.pairs.isEmpty ? .missing:.several
    }
    static var saved:String?{(try? String(contentsOf:targetURL,encoding:.utf8)).map(normalized)}
    // The same bytes an earlier build packaged, so saved calibrations keep matching.
    static func save(_ pair:ClosedCaseAirPods) throws {
        CaseStepArt.remember(productID:pair.productID)
        guard saved != pair.address else{return}
        try FileManager.default.createDirectory(at:targetURL.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(pair.address.utf8).write(to:targetURL,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:targetURL.path)
    }
    // Asks the system on a utility queue and answers on the main one; nil when it couldn't be read.
    static func survey(completion:@escaping(Survey?)->Void) {
        DispatchQueue.global(qos:.userInitiated).async{
            let result=toolOutput("/usr/sbin/system_profiler",["SPBluetoothDataType","-json"],timeout:20).flatMap{parse($0)}
            DispatchQueue.main.async{completion(result)}
        }
    }
    // A system tool's output, or nil if it fails or outlasts the timeout, so a hung tool can't leave Connect waiting.
    static func toolOutput(_ path:String,_ arguments:[String],timeout:TimeInterval)->Data? {
        let process=Process(),output=Pipe()
        process.executableURL=URL(fileURLWithPath:path);process.arguments=arguments
        process.standardOutput=output;process.standardError=FileHandle.nullDevice
        guard (try? process.run()) != nil else{return nil}
        var data=Data();let finished=DispatchSemaphore(value:0)
        DispatchQueue.global(qos:.userInitiated).async{
            data=output.fileHandleForReading.readDataToEndOfFile();process.waitUntilExit();finished.signal()
        }
        guard finished.wait(timeout:.now()+timeout) == .success else{
            if process.isRunning{process.terminate()}
            return nil
        }
        return process.terminationStatus==0 ? data:nil
    }
    static let bluetoothDenied="AirPalm 需要蓝牙权限才能连接 AirPods。请在「系统设置 → 隐私与安全性 → 蓝牙」中允许 AirPalm，再重新连接。"
    // ClosedCaseRestore's exit codes, in plain words.
    static func restoreFailure(_ status:Int32)->String {
        switch status {
        case 3:return "AirPods 没有响应。请开盖，短暂取出一只耳机再放回，然后重新连接。"
        case 4:return bluetoothDenied
        case 5:return "AirPods 与这台 Mac 的配对已失效。请在「系统设置 → 蓝牙」重新配对，再连接。"
        case 6:return Choice.bluetoothOff.failure!
        default:return "AirPalm 无法发起与 AirPods 的连接，请重试。"
        }
    }
    // Exits that mean the AirPods went quiet, not that anything here failed. They're usually asleep, and opening the lid wakes them.
    static func lostContact(_ status:Int32?)->Bool{status.map{[35,40,42,43,44].contains($0)} ?? false}
    // ClosedCaseMotion's exit codes (the table atop CaseSustainedRenewal.m), or nil for a crash.
    // Nil back means nothing to tell: a requested stop, or a case that finishes its own cleanup.
    static func helperFailure(_ status:Int32?,stopping:Bool)->String? {
        let reopen="请打开盒盖，取出一只耳机再放回，然后重新连接。"
        switch status {
        case 0,46:return nil
        case 2:return "AirPalm 无法启动运动组件。请退出并重新打开 AirPalm，再连接。"
        case 3:return "连接意外中断。请重新连接，然后开盖。"
        case 10,11:return "AirPalm 无法保存会话文件。请腾出磁盘空间，再重新连接。"
        case 12:return "AirPalm 无法确认要连接的 AirPods，请重新连接。"
        case 20:return bluetoothDenied
        case 21:return "蓝牙尚未准备就绪。请开启蓝牙，等几秒再连接。"
        case 22:return restoreFailure(5)
        case 23:return "AirPods 尚未连接。请开盖，在蓝牙菜单中选择耳机，再回到 AirPalm 重新连接。"
        case 24:return "此版本的 macOS 改变了 AirPalm 所需的蓝牙接口。请更新 AirPalm 后再尝试合盒控制。"
        case 25:return "其他应用正在使用 AirPods 的控制连接。请退出其他耳机管理工具后重试。"
        case 26:return "AirPods 未能重新连接。"+reopen
        case 27:return "AirPods 已重新连接，但运动数据通道未能建立。"+reopen
        case 28:return "AirPods 没有响应。"+reopen
        // Also what AirPods connected to an iPhone at the same time do: they answer the setup, then send nothing.
        case 30:return "AirPalm 没有收到运动数据。如果耳机也连着 iPhone，请先关闭 iPhone 的蓝牙。两只耳机留在盒内，保持开盖后重试。"
        case 31:return "AirPods 未返回型号信息。"+reopen
        case 32:return "无法确认这些耳机支持合盒控制所需的运动传感器。"
        case 34:return "AirPalm 无法识别充电盒。请使用这副 AirPods 原配的充电盒，再重新连接。"
        case 35:return "充电盒停止响应。请重新连接，然后开盖。"
        case 36:return "充电盒未接受 AirPalm 的请求。请开盖等几秒，再重新连接。"
        case 40:return "AirPods 停止响应。请重新连接，然后开盖。"
        case 41:return "AirPods 返回了无法识别的数据，AirPalm 已结束会话。请重新连接，然后开盖。"
        case 42:return "AirPalm 无法向耳机发送数据。请重新连接，然后开盖。如果反复出现，请关闭再开启蓝牙。"
        case 43:return "AirPods 的运动数据已中断。请重新连接，然后开盖。"
        case 44:return "与 AirPods 的连接已结束。请重新连接，然后开盖。"
        case 45:return "光标控制已停止，AirPods 可能仍在发送运动数据。请关闭再开启蓝牙以恢复连接。"
        case 50:return stopping ? nil:"AirPalm 停止响应，AirPods 的连接已关闭。请在光标页重新连接。"
        case 51:return stopping ? nil:"AirPalm 停止读取运动数据，AirPods 的连接已关闭。请在光标页重新连接。"
        case 52:return stopping ? nil:"AirPalm 停止后，AirPods 的连接已关闭。请在光标页重新连接。"
        case 53:return "AirPalm 已强制关闭 AirPods 的连接。如果光标或耳机异常，请关闭再开启蓝牙，然后重新连接。"
        default:return stopping ? nil:"AirPods 的连接意外中断。请重新连接，然后开盖。"
        }
    }
}

// Asks for Bluetooth at Connect, so the system prompt appears when it makes sense.
final class ClosedCaseBluetoothAccess:NSObject,CBCentralManagerDelegate {
    private var manager:CBCentralManager?,waiting:[(Bool)->Void]=[]
    static let settings=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
    func request(_ completion:@escaping(Bool)->Void) {
        switch CBManager.authorization {
        case .allowedAlways:completion(true)
        case .notDetermined:
            waiting.append(completion)
            if manager==nil{manager=CBCentralManager(delegate:self,queue:.main)}
        default:completion(false)
        }
    }
    func centralManagerDidUpdateState(_ central:CBCentralManager) {
        guard CBManager.authorization != .notDetermined else{return}
        let allowed=CBManager.authorization == .allowedAlways,answers=waiting
        waiting=[];manager=nil
        for answer in answers{answer(allowed)}
    }
}

// Apple's proximity-pairing broadcast as macOS hands it over (company ID first): 4C 00, type 07, length
// 19, prefix 01, the product ID little-endian, status, batteries, charge, then the lid byte, whose bit 3
// is set while the lid is closed. That byte is current only while an earbud reports being in the case
// (status bit 6 or bit 2). Nil for any other broadcast. The rest, an address fragment among it, is never read.
func closedCaseLidOpen(_ bytes:[UInt8],productID:UInt16)->Bool?{
    guard bytes.count==29,bytes[0]==0x4C,bytes[1]==0,bytes[2]==7,bytes[3]==0x19,bytes[4]==1,
          bytes[5]==UInt8(productID & 0xFF),bytes[6]==UInt8(productID>>8),bytes[7] & 0x44 != 0 else{return nil}
    return bytes[10] & 0x08==0
}

// After Connect with the lid shut, waits for it to open by listening for the AirPods' own broadcast, the
// one that shows the battery card on an iPhone. A matching broadcast can wake the workflow, and the
// helper connects only to the exact saved paired address. Return provides a manual wake if no name is advertised.
struct ClosedCaseLidWake {
    let productID:UInt16
    let name:String
    private var recentOpen:[UUID:Double]=[:]

    init(pair:ClosedCaseAirPods) {
        productID=pair.productID
        name=pair.name
    }

    mutating func observe(_ bytes:[UInt8],name advertisedName:String?,id:UUID,at now:Double)->Bool {
        guard let open=closedCaseLidOpen(bytes,productID:productID),
              advertisedName?.localizedCaseInsensitiveCompare(name) == .orderedSame else{return false}
        recentOpen=recentOpen.filter{now >= $0.value && now-$0.value<=2}
        guard open else{recentOpen[id]=nil;return false}
        return recentOpen.updateValue(now,forKey:id) != nil
    }
}

final class ClosedCaseLidWatcher:NSObject,CBCentralManagerDelegate {
    private var manager:CBCentralManager?,opened:(()->Void)?,ended=false
    private var wake:ClosedCaseLidWake
    init(pair:ClosedCaseAirPods,opened:@escaping()->Void){wake=ClosedCaseLidWake(pair:pair);self.opened=opened}
    func start(){manager=CBCentralManager(delegate:self,queue:.main)}
    func stop(){
        guard !ended else{return};ended=true
        manager?.stopScan();manager?.delegate=nil;manager=nil;opened=nil
    }
    func centralManagerDidUpdateState(_ central:CBCentralManager){
        if central.state == .poweredOn{central.scanForPeripherals(withServices:nil,options:[CBCentralManagerScanOptionAllowDuplicatesKey:true])}
    }
    func centralManager(_ central:CBCentralManager,didDiscover peripheral:CBPeripheral,advertisementData:[String:Any],rssi:NSNumber){
        guard let data=advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data else{return}
        guard wake.observe([UInt8](data),name:peripheral.name,id:peripheral.identifier,
                           at:ProcessInfo.processInfo.systemUptime) else{return}
        let fire=opened;opened=nil;fire?()
    }
}
