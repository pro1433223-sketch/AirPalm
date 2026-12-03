import Foundation

private func tapMotionRows(_ rows:[[Double]])->[[Double]]{
    rows.filter{$0.count==7}.sorted{first,second in
        first[2]==second[2] ? first[1]>second[1]:first[2]<second[2]
    }
}

enum ClosedCaseTapTiming {
    static let pairInterval=0.08...0.48
    static let trainingInterval=0.08...0.60
    static let fastPairBoundary=0.16
    static let settleAfterFirst=0.065
    static let fastSettle=0.027
    static let secondFirmnessShare=0.70

    static func matchesFirst(_ next:SIMD3<Double>,first:SIMD3<Double>,fast:Bool)->Bool{
        let nextSize=(next*next).sum().squareRoot(),firstSize=(first*first).sum().squareRoot()
        guard nextSize>0,firstSize>0 else{return false}
        let aligned=(next*first).sum()>=0.75*nextSize*firstSize
        return aligned && (!fast || nextSize>=firstSize*0.45)
    }

    static func interval(around usual:Double?)->ClosedRange<Double>{
        guard let usual,trainingInterval.contains(usual) else{return pairInterval}
        return pairInterval.lowerBound...min(trainingInterval.upperBound,max(0.40,usual+0.15))
    }
}

struct ClosedCaseDoubleTap<Value> {
    enum Result {case waiting,ignored,confirmed(Value)}
    var interval=ClosedCaseTapTiming.pairInterval
    private(set) var first:(time:Double,value:Value)?

    mutating func reset(){first=nil}

    @discardableResult
    mutating func expire(at time:Double)->Bool{
        guard let first,time-first.time>interval.upperBound else{return false}
        reset()
        return true
    }

    mutating func add(_ value:Value,at time:Double,compatible:(Value,Value)->Bool={_,_ in true})->Result{
        expire(at:time)
        if let first {
            guard time-first.time>=interval.lowerBound else{return .ignored}
            if compatible(first.value,value){reset();return .confirmed(first.value)}
        }
        first=(time,value)
        return .waiting
    }
}

// A finger tap on the front of the closed case, found in one earbud's raw motion (50 to 200 Hz).
// A finger on the front pushes one way: the sensor turns with the case, so however it's held, every recorded tap lines up
// with tapDirection, however light, and bumps elsewhere fall short. Strength and wobble overlap between the two, so they don't decide.
// The click is decided on the sample the spike arrives in, without waiting for the wobble to end. A first tap has to come from
// a still case, which keeps handling out; the finger's approach may drift it for up to 100 ms first. Just before a tap the case
// turned 28°/s at most, and just before tap-like jolts from moving it 41°/s or more, so turning asks for a firmer, more exact spike.
// A firm, exact spike with little turning counts even if the hand wasn't quite still. For a second after a tap the hand
// hasn't settled, so a spike there only has to come without much rotation.
// The thresholds come from closed-lid taps held in the hand, closed-lid handling and pointing (Tests/TapFixtures.csv)
// and from runs of the tap test.
struct ClosedCaseTapDetector {
    // tap: click where the pointer was before `since` (sensor seconds), and keep it there through the wobble.
    // repeated means it counted only because it came soon after another tap. release: the pointer can move again.
    enum Event:Equatable{case tap(since:Double,impact:Double,jolt:Double,repeated:Bool,impulse:SIMD3<Double>),release}
    // Accelerations in g, rotation in degrees per second, times in seconds, so any sample rate works.
    static let jolt=0.2,softJolt=0.12,repeatJolt=0.22,stillAcceleration=0.08,minimumAlignment=0.9
    static let frontTapDefault=0.08,frontTapRange=0.01...0.30,veryLightJolt=0.03
    static let learnedLightAlignment=0.70
    static func softThreshold(for jolt:Double)->Double{min(softJolt,jolt*0.6)}
    // A very light tap has a sharp onset. A gradual change over the spike
    // window can reach the same strength during ordinary pointing.
    static func hasTapOnset(spikeSize:Double,lastStep:Double,followup:Bool=false)->Bool{
        if spikeSize>=0.10{return true}
        return lastStep>=spikeSize*(spikeSize<frontTapDefault ? (followup ? 0.62:0.80):0.45)
    }
    // At the lowest settings, a sharp sample can be part of ordinary hand motion.
    // Compare it with the preceding 150 ms, leaving the final 20 ms for the tap's onset.
    fileprivate static func standsOutFromNoise(_ spikeSize:Double,at time:Double,recent:[Sample],after:Double = -.infinity,
                                               contrast:Double=2.5,below:Double=veryLightJolt)->Bool{
        guard spikeSize<below else{return true}
        let before=recent.filter{$0.t>=after && time-$0.t>0.02 && time-$0.t<=0.17}
        guard before.count>=3 else{return false}
        let mean=before.reduce(SIMD3<Double>.zero){$0+$1.a}/Double(before.count)
        let allowedNoise=spikeSize/contrast
        return before.allSatisfy{
            let residual=$0.a-mean
            return (residual*residual).sum()<=allowedNoise*allowedNoise
        }
    }
    // A small push during a sharp wrist turn can line up with the front of the case.
    static let lightTapImpactRotation=45.0
    static let stillRotation=40.0,calmLead=30.0,leadRotation=60.0,calmRepeat=45.0,repeatRotation=90.0,fastRotation=35.0,runStartRotation=150.0
    static let firmJolt=0.3,firmAlignment=0.95,echoShare=0.7
    static let tapDirection:SIMD3<Double>={let v=SIMD3(-0.84,0.29,-0.46);return v/(v*v).sum().squareRoot()}()
    // A spike is the change over spikeOver, measured across a gap of at most spikeGap.
    static let spikeOver=0.015,spikeGap=0.05,stillFor=0.13,stillWindow=0.15,leadIn=0.1,peakWithin=0.03,refractory=0.25,fastRefractory=0.12
    // Rotation just before a spike is judged up to impactFrom ahead of it, because the impact itself turns the case.
    static let repeatLeadIn=0.12,impactFrom=0.02,runFor=1.0,runStartAfter=0.06,steadyFor=0.2
    // The case drops runs of samples over 60 ms more than twice a second, so stillness rides out gaps up to this.
    static let maximumGap=0.25
    fileprivate struct Sample{let t:Double;let a:SIMD3<Double>;let w:SIMD3<Double>}
    // The way a finger on the front pushes this case's sensor, learned in setup if it isn't tapDirection.
    var direction=Self.tapDirection
    var hasLearnedDirection=false
    var pairInterval:ClosedRange<Double>?
    var hasLearnedCadence=false
    // How closely a spike must line up with direction. The back-tap detector accepts a little less, since a tap on
    // the back of a hand-held case rarely pushes exactly opposite to one on the front.
    var alignmentNeeded=Self.minimumAlignment
    var joltThreshold=Self.jolt
    private var recent:[Sample]=[],rotation:(t:Double,w:SIMD3<Double>)?
    // The sensor time of the last tap's impact spike, so two detectors can tell which push came first.
    private(set) var lastTap = -Double.infinity
    private var lastImpactVector=SIMD3<Double>.zero
    private var tapPeak=0.0,runFrom = -Double.infinity,steadyUntil:Double?
    // Jolts that didn't click, for the session log. The reader empties it.
    var ignored:[String]=[]
    private var lastIgnored = -Double.infinity,ignoredSize=0.0

    // Starting over lets go of a held pointer.
    mutating func reset()->[Event]{rotation=nil;runFrom = -Double.infinity;return restart()}
    private mutating func restart()->[Event]{
        let held=steadyUntil != nil;recent=[];steadyUntil=nil
        return held ? [.release]:[]
    }
    // Motion rows as the helper writes them: sequence, service (11 accelerometer, 12 gyroscope),
    // sensor microseconds, host uptime, then x, y, z in units of 1e-5. A batch can arrive out of order across services.
    mutating func feed(_ rows:[[Double]])->[Event]{
        tapMotionRows(rows).flatMap{feed(service:Int($0[1]),stamp:$0[2],x:$0[4],y:$0[5],z:$0[6])}
    }
    mutating func feed(service:Int,stamp:Double,x:Double,y:Double,z:Double)->[Event]{
        let t=stamp*1e-6,v=SIMD3(x,y,z)*1e-5
        guard t.isFinite,v.x.isFinite,v.y.isFinite,v.z.isFinite else{return []}
        if service==12{rotation=(t,v);return []}
        guard service==11 else{return []}
        if let last=recent.last,t<=last.t{return []}
        // Without a rotation close in time the shape can't be judged; after a long delivery gap it starts over.
        guard let rotation,abs(rotation.t-t)<=Self.maximumGap else{return restart()}
        var events:[Event]=[]
        if let last=recent.last,t-last.t>Self.maximumGap{events=restart()}
        let sample=Sample(t:t,a:v,w:rotation.w)
        defer{
            recent.append(sample)
            while let first=recent.first,t-first.t>Self.leadIn+Self.stillWindow+2*Self.maximumGap{recent.removeFirst()}
        }
        return events+step(sample)
    }
    private func length(_ v:SIMD3<Double>)->Double{(v*v).sum().squareRoot()}
    private mutating func step(_ s:Sample)->[Event]{
        var events:[Event]=[]
        if let steadyUntil,s.t>=steadyUntil{self.steadyUntil=nil;events.append(.release)}
        guard let before=recent.last(where:{s.t-$0.t>=Self.spikeOver}) ?? recent.first,s.t-before.t<=Self.spikeGap else{return events}
        let spike=s.a-before.a,size=length(spike),along=(spike*direction).sum()
        if s.t-lastTap<=Self.peakWithin{tapPeak=max(tapPeak,along)}
        let interval=s.t-lastTap
        let refractory=pairInterval?.lowerBound ?? Self.fastRefractory
        guard interval>=refractory,size>=Self.softThreshold(for:joltThreshold) else{return events}
        let pairing=pairInterval?.contains(interval) == true
        let fastPair=pairing && interval<ClosedCaseTapTiming.fastPairBoundary
        let distinctSecond=pairing && ClosedCaseTapTiming.matchesFirst(spike,first:lastImpactVector,fast:fastPair)
        let settledAfter=pairing ? lastTap+(fastPair ? ClosedCaseTapTiming.fastSettle:ClosedCaseTapTiming.settleAfterFirst):-Double.infinity
        let trainedPair=hasLearnedDirection && hasLearnedCadence && pairInterval != nil
        // Check strength and direction separately, as in training. A paired click
        // can use a weaker first impact because that impact alone cannot click.
        let loosePair=trainedPair && joltThreshold<Self.veryLightJolt
        let firmnessShare=loosePair ? (distinctSecond ? 0.60:0.70):(distinctSecond ? ClosedCaseTapTiming.secondFirmnessShare:1)
        let requiredJolt=joltThreshold*firmnessShare
        let learnedLightTap=hasLearnedDirection && joltThreshold<Self.veryLightJolt &&
            size<(loosePair ? Self.frontTapDefault:Self.veryLightJolt)
        let amplitude=learnedLightTap ? size:along
        let alignment=learnedLightTap ? (loosePair ? 0.60:Self.learnedLightAlignment):alignmentNeeded
        guard along>=size*alignment else{
            // The rebound of any jolt points backwards, so only forward ones say anything about a tap.
            if size>=joltThreshold,along>0{ignore(s.t,size,String(format:"not on the front, alignment %.2f, jolt %.3f g",along/size,size))}
            return events
        }
        guard amplitude>=requiredJolt else{
            ignore(s.t,amplitude,String(format:"too soft, %.3f g (threshold %.3f g)",amplitude,requiredJolt))
            return events
        }
        if let previous=recent.last,!Self.hasTapOnset(spikeSize:size,lastStep:length(s.a-previous.a),followup:distinctSecond){
            ignore(s.t,along,String(format:"gradual movement, %.2f g",along))
            return events
        }
        guard Self.standsOutFromNoise(size,at:fastPair ? lastTap:s.t,recent:recent,
                                     after:fastPair ? -.infinity:settledAfter,contrast:distinctSecond || loosePair ? 2:2.5,
                                     below:loosePair ? Self.frontTapDefault:Self.veryLightJolt) else{
            ignore(s.t,along,String(format:"within recent motion noise, %.3f g",along))
            return events
        }
        let lead=rotations(from:s.t-Self.leadIn,to:s.t-Self.impactFrom).max(),justBefore=rotations(from:s.t-Self.repeatLeadIn,to:s.t-Self.impactFrom).max()
        // A case turning a little is often about to be moved, so a tap then has to be firmer and more exact.
        let firm=along>=Self.firmJolt && along>=size*Self.firmAlignment
        let base=still(before:s.t-Self.leadIn),first=base != nil && lead ?? 0<=(firm ? Self.leadRotation:Self.calmLead)
        let shortLead=rotations(from:s.t-0.085,to:s.t-Self.impactFrom)
        let trainedFirst=loosePair && learnedLightTap && shortLead.count>=2 && shortLead.allSatisfy{$0<=Self.calmRepeat}
        let pairLead=rotations(from:max(settledAfter,s.t-Self.leadIn),to:s.t-(fastPair ? 0.012:Self.impactFrom))
        let quietSecond=distinctSecond && pairLead.count>=(fastPair ? 1:2) &&
            pairLead.allSatisfy{$0<=(fastPair ? Self.calmRepeat:Self.calmLead)}
        // After training, an aligned jolt from a steady hold can briefly turn the case on impact.
        let impactRotation=length(s.w)
        if along<Self.jolt,impactRotation>Self.lightTapImpactRotation{
            let precedingRotation=recent.last.map{length($0.w)} ?? .infinity
            let quietAtOnset=precedingRotation<=Self.calmLead
            let learnedImpact=hasLearnedDirection && (first || quietSecond) && quietAtOnset &&
                along>=joltThreshold*1.4 && along>=size*Self.firmAlignment
            let abruptRotation=precedingRotation<=Self.calmRepeat ||
                (precedingRotation<=Self.repeatRotation && impactRotation>=2*precedingRotation+Self.calmRepeat)
            let learnedPairImpact=loosePair && (trainedFirst || quietSecond) && abruptRotation
            guard learnedImpact || learnedPairImpact || (quietSecond && impactRotation<=2*Self.lightTapImpactRotation) else{
                ignore(s.t,along,String(format:"jolt %.3f g, rotating %.0f°/s at impact",along,impactRotation))
                return events
            }
        }
        let exact=firm && justBefore.map{$0<=Self.calmRepeat} ?? false
        // A spike turned down a moment ago starts a run for the next tap, not for the rest of itself.
        let repeated=s.t-runFrom<=Self.runFor && (runFrom==lastTap || s.t-runFrom>=Self.runStartAfter) && along>=Self.repeatJolt && justBefore.map{$0<=(firm ? Self.repeatRotation:Self.calmRepeat)} ?? false
        // Soon after a click, a tap's own echo is much weaker than it and comes with the hand turning.
        if interval<Self.refractory,!quietSecond{
            guard repeated,along>=tapPeak*Self.echoShare,justBefore ?? .infinity<=Self.fastRotation else{return events}
        }
        guard first || trainedFirst || repeated || exact || quietSecond else{
            // A tap turned down for coming straight after a move still starts a run, so the next one counts.
            if along>=Self.repeatJolt,let justBefore,justBefore<=Self.runStartRotation{runFrom=s.t}
            ignore(s.t,along,base==nil ? unsteady(before:s.t-Self.leadIn,along:along):String(format:"jolt %.2f g, rotating %.0f°/s just before",along,lead ?? 0))
            return events
        }
        // The finger's approach may drift the case a little; the click belongs where that began.
        let drift=base.flatMap{base in recent.first{$0.t>=s.t-Self.leadIn && length($0.a-base)>Self.stillAcceleration}?.t}
        if steadyUntil != nil{events.append(.release)}
        lastTap=s.t;lastImpactVector=spike;tapPeak=along;runFrom=s.t;steadyUntil=s.t+Self.steadyFor
        return events+[.tap(since:min(drift ?? before.t,before.t),impact:s.t,jolt:amplitude,repeated:!first && repeated,impulse:spike)]
    }
    private func rotations(from:Double,to:Double)->[Double]{recent.filter{$0.t>=from && $0.t<=to}.map{length($0.w)}}
    // A spike can be turned down twice on its way up, so a much stronger reason still gets logged.
    private mutating func ignore(_ t:Double,_ size:Double,_ why:String){
        guard t-lastIgnored>=Self.refractory || size>ignoredSize*1.5 else{return}
        lastIgnored=t;ignoredSize=size;ignored.append(String(format:"ignored at %.2f: ",t)+why)
    }
    private func unsteady(before end:Double,along:Double)->String{
        let window=recent.filter{$0.t<end && end-$0.t<=Self.stillWindow}
        return String(format:"sudden %.2f g, not still before it, %d samples, rotating up to %.0f°/s",along,window.count,window.map{length($0.w)}.max() ?? 0)
    }
    // The resting acceleration over about 140 ms ending at `end`, if the case was still then. A gap in that window
    // borrows earlier samples, up to one gap's worth, so it only means fewer samples to judge by.
    private func still(before end:Double)->SIMD3<Double>?{Self.still(recent,before:end)}
    fileprivate static func still(_ recent:[Sample],before end:Double)->SIMD3<Double>?{
        func length(_ v:SIMD3<Double>)->Double{(v*v).sum().squareRoot()}
        let earlier=recent.filter{$0.t<end}
        var window=earlier.filter{end-$0.t<=Self.stillWindow}
        while window.count<3 || end-(window.first?.t ?? end)<Self.stillFor,
              let more=earlier.last(where:{$0.t<(window.first?.t ?? end)}),end-more.t<=Self.stillWindow+Self.maximumGap{window.insert(more,at:0)}
        guard window.count>=3,let first=window.first,end-first.t>=Self.stillFor else{return nil}
        let base=window.reduce(SIMD3<Double>.zero){$0+$1.a}/Double(window.count)
        guard window.allSatisfy({length($0.w)<=Self.stillRotation && length($0.a-base)<=Self.stillAcceleration}) else{return nil}
        return base
    }
}

// Learns which way a person's taps push the sensor, from a few taps on a still case in any direction. A person whose
// taps already line up with tapDirection keeps it, because it comes from many more taps than three.
struct ClosedCaseTapLearner {
    // agreeing is the largest group of taps so far that went the same way.
    enum Event:Equatable{
        case tap(agreeing:Int,total:Int,interval:Double?=nil),waitingForSecond(impact:Double),secondMissing
        case tooSoft,unsteady,noisy,gradual,finished(direction:SIMD3<Double>,interval:Double?),failed
    }
    static let taps=3,mostTaps=6,tapsAgree=0.9,lightTapsAgree=0.82,keepDefault=0.95,refractory=0.4,softAfter=0.08,windUp=2.0,windUpWithin=0.05
    private typealias Detector=ClosedCaseTapDetector
    var joltThreshold=ClosedCaseTapDetector.jolt
    var trainsDoubleTaps=false
    private var tapPair=ClosedCaseDoubleTap<SIMD3<Double>>(interval:ClosedCaseTapTiming.trainingInterval)
    private var recent:[Detector.Sample]=[],rotation:(t:Double,w:SIMD3<Double>)?,lastTap = -Double.infinity,lastFeedback = -Double.infinity,softSince:Double?
    private var pushing:(start:Double,first:SIMD3<Double>,strongest:SIMD3<Double>)?
    private(set) var pushes:[SIMD3<Double>]=[]
    private var intervals:[Double]=[]
    private var done=false

    mutating func feed(_ rows:[[Double]])->[Event]{
        tapMotionRows(rows).flatMap{feed(service:Int($0[1]),stamp:$0[2],x:$0[4],y:$0[5],z:$0[6])}
    }
    private func length(_ v:SIMD3<Double>)->Double{(v*v).sum().squareRoot()}
    mutating func feed(service:Int,stamp:Double,x:Double,y:Double,z:Double)->[Event]{
        let t=stamp*1e-6,v=SIMD3(x,y,z)*1e-5
        guard !done,t.isFinite,v.x.isFinite,v.y.isFinite,v.z.isFinite else{return []}
        if service==12{rotation=(t,v);return []}
        guard service==11,let rotation,abs(rotation.t-t)<=Detector.maximumGap else{return []}
        if let last=recent.last,t<=last.t{return []}
        var events:[Event]=[]
        if trainsDoubleTaps,tapPair.expire(at:pushing?.start ?? t){events.append(.secondMissing)}
        let sample=Detector.Sample(t:t,a:v,w:rotation.w)
        defer{
            recent.append(sample)
            while let first=recent.first,t-first.t>Detector.leadIn+Detector.stillWindow+2*Detector.maximumGap{recent.removeFirst()}
        }
        guard let before=recent.last(where:{t-$0.t>=Detector.spikeOver}) ?? recent.first,t-before.t<=Detector.spikeGap else{return events}
        let spike=v-before.a
        // The first push is the finger's: what follows it, however strong, is the case rebounding.
        if let pushing{
            let along=(spike*pushing.first).sum()
            if t-pushing.start<=Detector.peakWithin,along>0{
                if length(spike)>length(pushing.strongest){self.pushing!.strongest=spike}
                return events
            }
            if t-pushing.start<=Self.windUpWithin{
                // The case can shift the other way just before a hard tap lands: a far bigger push this soon is the finger.
                if along<0,length(spike)>=Self.windUp*length(pushing.strongest){self.pushing=(t,spike,spike);lastTap=t}
                return events
            }
            self.pushing=nil
            return events+record(pushing.strongest,at:pushing.start)
        }
        // A firm tap passes through this size on its way up, so too soft has to wait and see.
        if let softSince,t-softSince>=Self.softAfter{self.softSince=nil;lastFeedback=t;events.append(.tooSoft)}
        let size=length(spike)
        let refractory=trainsDoubleTaps ? tapPair.interval.lowerBound:Self.refractory
        guard t-lastTap>=refractory,size>=Detector.softThreshold(for:joltThreshold) else{return events}
        let first=tapPair.first
        let fastPair=first.map{t-$0.time<ClosedCaseTapTiming.fastPairBoundary} ?? false
        let distinctSecond=first.map{ClosedCaseTapTiming.matchesFirst(spike,first:$0.value,fast:fastPair)} ?? false
        let requiredJolt=distinctSecond ? joltThreshold*ClosedCaseTapTiming.secondFirmnessShare:joltThreshold
        if size>=requiredJolt{softSince=nil}
        // Judge steadiness before impact. The tap itself can briefly turn the case.
        let lead=size>=Detector.firmJolt ? Detector.leadRotation:Detector.calmLead
        let calm=recent.filter{$0.t>=t-Detector.leadIn && $0.t<=t-Detector.impactFrom}.allSatisfy{length($0.w)<=lead}
        let afterFirst=first.map{$0.time+ClosedCaseTapTiming.settleAfterFirst} ?? -.infinity
        let shortLead=recent.filter{$0.t>=t-0.085 && $0.t<=t-Detector.impactFrom}
        let steadiedForTraining=trainsDoubleTaps && shortLead.count>=2 && shortLead.allSatisfy{length($0.w)<=Detector.calmRepeat}
        // The second sharp impact belongs to this training pair even if the first one briefly shook the case.
        guard distinctSecond || steadiedForTraining || (calm && Detector.still(recent,before:t-Detector.leadIn) != nil) else{
            if size>=joltThreshold,t-lastFeedback>=Self.refractory{lastFeedback=t;events.append(.unsteady)}
            return events
        }
        guard size>=requiredJolt else{
            if softSince==nil,t-lastFeedback>=Self.refractory{softSince=t}
            return events
        }
        if let previous=recent.last,!Detector.hasTapOnset(spikeSize:size,lastStep:length(v-previous.a),followup:distinctSecond){
            if t-lastFeedback>=Self.refractory{lastFeedback=t;events.append(.gradual)}
            return events
        }
        guard Detector.standsOutFromNoise(size,at:fastPair ? (first?.time ?? t):t,recent:recent,
                                          after:fastPair ? -.infinity:afterFirst,contrast:distinctSecond ? 2:2.5) else{
            if t-lastFeedback>=Self.refractory{lastFeedback=t;events.append(.noisy)}
            return events
        }
        lastTap=t;pushing=(t,spike,spike)
        return events
    }
    private mutating func record(_ push:SIMD3<Double>,at time:Double)->[Event]{
        if trainsDoubleTaps{
            let firstTime=tapPair.first?.time ?? time
            switch tapPair.add(push,at:time,compatible:{ClosedCaseTapTiming.matchesFirst($1,first:$0,fast:time-firstTime<ClosedCaseTapTiming.fastPairBoundary)}){
            case .waiting:return [.waitingForSecond(impact:time)]
            case .ignored:return []
            case .confirmed(let first):pushes.append(Self.unit(first)+Self.unit(push));intervals.append(time-firstTime)
            }
        }else{pushes.append(push)}
        return finish()
    }
    private mutating func finish()->[Event]{
        let agreement=joltThreshold<Detector.veryLightJolt ? Self.lightTapsAgree:Self.tapsAgree
        let group=Self.largestGroup(pushes,agreement:agreement)
        var events:[Event]=[.tap(agreeing:group.count,total:pushes.count,interval:trainsDoubleTaps ? intervals.last:nil)]
        if group.count>=Self.taps{
            let mean=Self.unit(group.reduce(SIMD3<Double>.zero){$0+Self.unit(pushes[$1])})
            let sorted=group.compactMap{intervals.indices.contains($0) ? intervals[$0]:nil}.sorted()
            let usual:Double?=sorted.isEmpty ? nil:sorted[sorted.count/2]
            done=true;events.append(.finished(direction:(mean*Detector.tapDirection).sum()>=Self.keepDefault ? Detector.tapDirection:mean,interval:usual))
        }else if pushes.count>=Self.mostTaps{done=true;events.append(.failed)}
        return events
    }
    private static func unit(_ v:SIMD3<Double>)->SIMD3<Double>{v/max((v*v).sum().squareRoot(),1e-9)}
    private static func largestGroup(_ pushes:[SIMD3<Double>],agreement:Double)->[Int]{
        let units=pushes.map(unit)
        return units.map{one in units.indices.filter{(one*units[$0]).sum()>=agreement}}.max{$0.count<$1.count} ?? []
    }
}

// Recorded segments: real front taps (tap*, and the run of hand-held ones in held), lid closing, pointing,
// and the strongest closed-lid handling jolts with no tap.
func loadClosedCaseTapFixtures(_ url:URL) throws -> [(name:String,rows:[[Double]])] {
    var segments:[(name:String,rows:[[Double]])]=[]
    for line in try String(contentsOf:url,encoding:.utf8).split(separator:"\n") where !line.hasPrefix("#") {
        let fields=line.split(separator:",")
        guard fields.count==6,let service=Double(fields[1]),let stamp=Double(fields[2]),
              let x=Double(fields[3]),let y=Double(fields[4]),let z=Double(fields[5]) else{throw LessonError.message("Invalid tap fixture row.")}
        let name=String(fields[0]),row=[0,service,stamp+1e9,0,x,y,z]
        if segments.last?.name==name{segments[segments.count-1].rows.append(row)}else{segments.append((name,[row]))}
    }
    return segments
}

func runClosedCaseTapChecks(fixtures:URL?) throws {
    func replay(_ rows:[[Double]],batch:Int,firmness:Double=ClosedCaseTapDetector.jolt,learned:Bool=false,pairMode:Bool=false,cadence:Double?=nil)->[ClosedCaseTapDetector.Event]{
        var detector=ClosedCaseTapDetector(),events:[ClosedCaseTapDetector.Event]=[]
        detector.joltThreshold=firmness
        detector.hasLearnedDirection=learned
        detector.pairInterval=pairMode ? ClosedCaseTapTiming.interval(around:cadence):nil
        detector.hasLearnedCadence=cadence != nil
        var index=0
        while index<rows.count{events+=detector.feed(Array(rows[index..<min(rows.count,index+batch)]));index+=batch}
        return events+detector.reset()
    }
    func taps(_ events:[ClosedCaseTapDetector.Event])->[Double]{events.compactMap{if case .tap(let since,_,_,_,_)=$0{return since};return nil}}
    func pairClicks(_ events:[ClosedCaseTapDetector.Event],cadence:Double?=nil)->[Double]{
        var pair=ClosedCaseDoubleTap<(since:Double,impulse:SIMD3<Double>)>(interval:ClosedCaseTapTiming.interval(around:cadence))
        return events.compactMap{event in
            guard case .tap(let since,let impact,_,_,let impulse)=event else{return nil}
            let fast=impact-(pair.first?.time ?? impact)<ClosedCaseTapTiming.fastPairBoundary
            guard case .confirmed(let first)=pair.add((since,impulse),at:impact,compatible:{
                ClosedCaseTapTiming.matchesFirst($1.impulse,first:$0.impulse,fast:fast)
            }) else{return nil}
            return first.since
        }
    }
    // Every click holds the pointer and is let go before the next, so the pointer is never left frozen.
    func balanced(_ events:[ClosedCaseTapDetector.Event])->Bool{
        var held=false
        for event in events{
            switch event{case .tap:if held{return false};held=true;case .release:if !held{return false};held=false}
        }
        return !held
    }
    // Synthetic motion (50 Hz unless given a period): a still case at rest under gravity, with what happens after a second.
    // Each gyroscope reading lands a quarter period before its accelerometer one; `drop` skips samples by index.
    func motion(_ seconds:Double,period:Double=0.02,drop:(Int)->Bool={_ in false},_ shape:(Double)->(SIMD3<Double>,Double))->[[Double]]{
        (0..<Int((seconds/period).rounded())).filter{!drop($0)}.flatMap{i->[[Double]] in
            let t=Double(i)*period,(a,w)=shape(t),stamp=1e9+t*1e6
            return [[0,12,stamp-period*2.5e5,0,w*1e5,0,0],[0,11,stamp,0,a.x*1e5,a.y*1e5,a.z*1e5]]
        }
    }
    let rest=SIMD3(-0.8,-0.1,0.6),front=ClosedCaseTapDetector.tapDirection
    let still=motion(3){_ in (rest,0.8)}
    let tapped=motion(2){t in
        let k=Int(((t-1)/0.02).rounded())
        return k==0 ? (rest+front*0.5,85):k==1 ? (rest+SIMD3(0.2,0,0),70):(1...5).contains(k) ? (rest,30):(rest,0.8)
    }
    let turned=motion(2){t in t<1 ? (rest,0.8):(SIMD3(-0.6,-0.1,0.8),t<1.5 ? 120:5)}
    // A firm tap can leave the hand holding the case about 8° differently.
    let tilted=motion(2){t in
        let k=Int(((t-1)/0.02).rounded()),left=rest+SIMD3(0.14,0,0)
        return k==0 ? (rest+front*0.5,85):k==1 ? (rest+SIMD3(0.2,0,0),70):(1...5).contains(k) ? (left,30):t>1 ? (left,0.8):(rest,0.8)
    }
    let moving=motion(2){t in (rest+front*(t>1 && t<1.03 ? 0.5:0),60)}
    // The same small, short jolt counts on the front and not from another direction.
    func small(_ push:SIMD3<Double>)->[[Double]]{
        motion(2){t in
            let k=Int(((t-1)/0.02).rounded())
            return k==0 ? (rest+push,30):(1...3).contains(k) ? (rest,10):(rest,0.8)
        }
    }
    guard replay(still,batch:4).isEmpty else{throw LessonError.message("A still case must not click.")}
    let one=replay(tapped,batch:4)
    guard taps(one).count==1,abs(taps(one)[0]-(1e3+1))<0.021,case .tap=one.first,balanced(one) else{
        throw LessonError.message("A tap after a still moment must click once at the jolt, holding the pointer.")
    }
    guard taps(replay(tilted,batch:4)).count==1,balanced(replay(tilted,batch:4)) else{throw LessonError.message("A tap that tilts the case a little must still click.")}
    guard taps(replay(turned,batch:4)).isEmpty,balanced(replay(turned,batch:4)) else{throw LessonError.message("Turning the case must not click.")}
    guard taps(replay(moving,batch:4)).isEmpty else{throw LessonError.message("A jolt while the case is rotating must not click.")}
    guard taps(replay(small(SIMD3(0,0,0.3)),batch:4)).isEmpty,balanced(replay(small(SIMD3(0,0,0.3)),batch:4)) else{throw LessonError.message("A bump from another direction must not click.")}
    guard taps(replay(small(front*0.3),batch:4)).count==1 else{throw LessonError.message("A light tap on the front must click.")}
    // Differently sized batches, and services interleaved differently inside one, give the same result.
    guard replay(tapped,batch:1)==one,replay(tapped,batch:9)==one else{throw LessonError.message("Tap detection must not depend on batch size.")}
    var swapped=tapped;for i in stride(from:0,to:swapped.count-1,by:2){swapped.swapAt(i,i+1)}
    guard replay(swapped,batch:2)==one else{throw LessonError.message("Tap detection must not depend on row order within a batch.")}
    // A long delivery gap after the click lets go of the pointer.
    let cut=replay(tapped.filter{$0[2]<1e9+1.03e6 || $0[2]>1e9+1.3e6},batch:4)
    guard taps(cut).count==1,balanced(cut) else{throw LessonError.message("A gap after a click must release the pointer.")}
    // Short gaps, like the ones the case drops several times a second, don't lose the tap: one inside the still
    // moment, one at its start, and one hiding the ringing right after the jolt.
    for (from,to) in [(0.76,0.86),(0.70,0.80),(1.01,1.11)]{
        let events=replay(tapped.filter{$0[2]<1e9+from*1e6 || $0[2]>1e9+to*1e6},batch:4)
        guard taps(events).count==1,balanced(events) else{throw LessonError.message("A 100 ms gap at \(from) s must not lose the tap.")}
    }
    // A gap just before the jolt could hide the case starting to move, so that jolt doesn't count.
    guard replay(tapped.filter{$0[2]<1e9+0.87e6 || $0[2]>1e9+0.99e6},batch:4).isEmpty else{
        throw LessonError.message("A jolt right after a gap must not click.")
    }
    let hiddenTurn=replay(turned.filter{$0[2]<1e9+1.01e6 || $0[2]>1e9+1.11e6},batch:4)
    guard taps(hiddenTurn).isEmpty,balanced(hiddenTurn) else{throw LessonError.message("A turn hidden by a gap must not click.")}
    // Two jolts 180 ms apart are one tap if the case is turning between them.
    let twice=motion(2){t in
        let k=Int(((t-1)/0.02).rounded())
        return k==0 || k==9 ? (rest+front*0.5,85):(1...4).contains(k) ? (rest,40):(5...14).contains(k) ? (rest,8):(rest,0.8)
    }
    guard taps(replay(twice,batch:4)).count==1 else{throw LessonError.message("A second jolt inside 250 ms must not click again.")}
    // At 200 Hz, with the rotation a sample or two behind the jolt and every third sample missing, it's the same tap.
    let fast=motion(2,period:0.005,drop:{$0%3==1}){t in
        let k=Int(((t-1)/0.005).rounded())
        return k==0 ? (rest+front*0.5,0.8):k==1 ? (rest+SIMD3(0.3,0,0.1),40):k==2 ? (rest+SIMD3(0.1,0,0),85)
            :(3...30).contains(k) ? (rest,30):(rest,0.8)
    }
    for batch in [1,7,20]{
        let events=replay(fast,batch:batch)
        guard taps(events).count==1,abs(taps(events)[0]-(1e3+1))<0.021,case .tap=events.first,balanced(events) else{
            throw LessonError.message("A 200 Hz tap must click once at the jolt, holding the pointer.")
        }
    }
    let fastTurn=replay(motion(2,period:0.005){t in t<1 ? (rest,0.8):(SIMD3(-0.6,-0.1,0.8),t<1.5 ? 120:5)},batch:20)
    guard replay(motion(3,period:0.005){_ in (rest,0.8)},batch:20).isEmpty,taps(fastTurn).isEmpty,balanced(fastTurn) else{
        throw LessonError.message("At 200 Hz a still or turned case must not click.")
    }
    // Quick taps: the hand is still moving from the last tap, so only a firm spike without much rotation counts.
    // The first is always a real tap; `push` is what follows it.
    func run(_ times:[Double],push:SIMD3<Double>=front*0.5,rotation:Double=50,from:Double?=nil)->[ClosedCaseTapDetector.Event]{
        replay(motion(4){t in
            let hit=times.contains{abs($0-t)<0.005},first=abs(times[0]-t)<0.005
            return (rest+(first ? front*0.5:hit ? push:.zero),t>(from ?? times[0]) ? rotation:0.8)
        },batch:4)
    }
    let quick=run([1,1.5,2])
    guard taps(quick).count==3,balanced(quick) else{throw LessonError.message("Quick taps must each click.")}
    guard quick.filter({if case .tap(_,_,_,true,_)=$0{return true};return false}).count==2 else{throw LessonError.message("Only taps after the first count as repeats.")}
    guard taps(run([1,1.5],rotation:120)).count==1 else{throw LessonError.message("A repeat tap while the case is turning fast must not click.")}
    guard taps(run([1,1.5],push:front*0.22)).count==1 else{throw LessonError.message("A soft repeat while the case is turning must not click.")}
    let double=run([1,1.18],rotation:20)
    guard taps(double).count==2,balanced(double) else{throw LessonError.message("A fast second tap must click.")}
    guard taps(run([1,1.18],push:front*0.25,rotation:20)).count==1 else{throw LessonError.message("A tap's weak echo must not click.")}
    guard taps(run([1,1.1],rotation:20)).count==1 else{throw LessonError.message("Nothing clicks within 120 ms of a click.")}
    guard taps(run([1,1.5],push:SIMD3(0,0,0.5))).count==1 else{throw LessonError.message("A repeat from another direction must not click.")}
    guard taps(run([1,2.5])).count==1 else{throw LessonError.message("A run of taps must end after a second.")}
    let late=taps(run([1,1.6],from:0))
    guard late.count==1,abs(late[0]-(1e3+1.6))<0.021 else{throw LessonError.message("A tap turned down for moving must start a run.")}
    // A firm, exact spike with little turning needs no stillness; a softer one does.
    func unsteady(_ push:SIMD3<Double>)->[ClosedCaseTapDetector.Event]{
        replay(motion(2){t in
            let k=Int((t/0.02).rounded())
            return (rest+(abs(t-1)<0.005 ? push:SIMD3(k%2==0 ? 0.2:0,0,0)),20)
        },batch:4)
    }
    guard taps(unsteady(front*0.5)).count==1 else{throw LessonError.message("A firm tap on a slightly unsteady case must click.")}
    guard taps(unsteady(front*0.22)).isEmpty else{throw LessonError.message("A soft jolt on an unsteady case must not click.")}
    // Learning: three taps at one second and a half apart on a still case.
    let sideways=SIMD3(0.3,0.9,-0.3)/(SIMD3(0.3,0.9,-0.3)*SIMD3(0.3,0.9,-0.3)).sum().squareRoot()
    func tapping(_ pushes:[SIMD3<Double>],period:Double=0.02,rotation:Double=0.8)->[[Double]]{
        motion(Double(pushes.count)*1.5+1,period:period){t in
            for (index,push) in pushes.enumerated() where abs(t-1-Double(index)*1.5)<period/4{return (rest+push,rotation)}
            return (rest,rotation)
        }
    }
    func learn(_ rows:[[Double]],firmness:Double=ClosedCaseTapDetector.jolt)->[ClosedCaseTapLearner.Event]{
        var learner=ClosedCaseTapLearner();learner.joltThreshold=firmness;return learner.feed(rows)
    }
    func direction(_ events:[ClosedCaseTapLearner.Event])->SIMD3<Double>?{events.compactMap{if case .finished(let d,_)=$0{return d};return nil}.first}
    let elsewhere=tapping([sideways*0.5,sideways*0.4,sideways*0.6])
    guard let learned=direction(learn(elsewhere)),(learned*sideways).sum()>0.99 else{throw LessonError.message("Three taps one way must teach that direction.")}
    guard taps(replay(elsewhere,batch:4)).isEmpty else{throw LessonError.message("Taps from elsewhere must not click before they're learned.")}
    var taught=ClosedCaseTapDetector();taught.direction=learned
    guard taught.feed(elsewhere).filter({if case .tap=$0{return true};return false}).count==3 else{throw LessonError.message("A learned direction must click on those taps.")}
    guard direction(learn(tapping([front*0.5,front*0.4,front*0.6])))==front else{throw LessonError.message("Taps along the known direction must keep it.")}
    let across=SIMD3(0.46,0,-0.84)
    guard direction(learn(tapping([sideways*0.5,across*0.5,sideways*0.5,sideways*0.5]))) != nil else{throw LessonError.message("One stray tap must not spoil the others.")}
    let scattered=learn(tapping([sideways,across,front,sideways,across,front].map{$0*0.5}))
    guard direction(scattered)==nil,scattered.contains(.tap(agreeing:2,total:6)),scattered.last == .failed else{throw LessonError.message("Taps that never agree must fail.")}
    guard learn(tapping([sideways*0.5],rotation:60)) == [.unsteady] else{throw LessonError.message("A jolt while the case is turning must ask for a steadier hold.")}
    guard learn(tapping([sideways*0.15])) == [.tooSoft] else{throw LessonError.message("A soft tap must ask for a firmer one.")}
    let lightFirmness=ClosedCaseTapDetector.frontTapDefault
    let lightTap=small(front*0.09)
    let slowShift=motion(2,period:0.005){t in
        let step=max(0,min(4,Int(((t-1)/0.005).rounded())+1))
        return (rest+front*(0.023*Double(step)),0.8)
    }
    let wristTurn=motion(2){t in
        abs(t-1)<0.005 ? (rest+front*0.09,63):(rest,0.8)
    }
    let pairedWristTurn=stride(from:0,to:wristTurn.count,by:2).flatMap{index in
        var gyro=wristTurn[index]
        let accel=wristTurn[index+1]
        gyro[2]=accel[2]
        return [accel,gyro]
    }
    guard taps(replay(lightTap,batch:4)).isEmpty,
          taps(replay(lightTap,batch:4,firmness:lightFirmness)).count==1,
          taps(replay(small(front*0.065),batch:4,firmness:lightFirmness)).isEmpty,
          taps(replay(slowShift,batch:4,firmness:lightFirmness)).isEmpty,
          direction(learn(slowShift,firmness:lightFirmness))==nil,
          taps(replay(small(sideways*0.16),batch:4,firmness:lightFirmness)).isEmpty,
          taps(replay(tapping([front*0.16],rotation:60),batch:4,firmness:lightFirmness)).isEmpty,
          taps(replay(pairedWristTurn,batch:4,firmness:lightFirmness)).isEmpty,
          direction(learn(pairedWristTurn,firmness:lightFirmness))==nil,
          direction(learn(tapping([sideways*0.09,sideways*0.10,sideways*0.09]),firmness:lightFirmness)) != nil else{
        throw LessonError.message("Light taps must train and click without accepting weaker, off-axis or rotating disturbances.")
    }
    let softestFirmness=ClosedCaseTapDetector.frontTapRange.lowerBound
    let nearMinimum=softestFirmness*1.2
    // A low-amplitude pair can click without the old 0.22 g repeat threshold.
    func impacts(_ times:[Double],period:Double=0.02)->[[Double]]{
        motion(6,period:period){t in
            let hit=times.contains{abs(t-$0)<period/4}
            return (rest+(hit ? front*nearMinimum:.zero),hit ? 25:0.8)
        }
    }
    for period in [0.02,0.005]{
        let pairs=replay(impacts([1,1.24,2,2.24],period:period),batch:5,firmness:softestFirmness,learned:true,pairMode:true)
        let clicks=pairClicks(pairs)
        guard clicks.count==2,abs(clicks[0]-1001)<0.03,abs(clicks[1]-1002)<0.03,
              pairClicks(replay(impacts([1,1.06,2,2.64],period:period),batch:5,firmness:softestFirmness,pairMode:true)).isEmpty else{
            throw LessonError.message("Each light pair should click once at its first position. A single, echo or late second tap must not click.")
        }
        let quickSoftPair=motion(2,period:period){t in
            if abs(t-1)<period/4{return (rest+front*0.013,0.8)}
            if abs(t-1.10)<period/4{return (rest+front*0.008,60)}
            return (rest,0.8)
        }
        guard pairClicks(replay(quickSoftPair,batch:5,firmness:softestFirmness,learned:true,pairMode:true)).count==1 else{
            throw LessonError.message("A fast second tap may be softer even when the impact turns the case.")
        }
    }
    var pair=ClosedCaseDoubleTap<Int>()
    _=pair.add(1,at:1)
    pair.reset()
    guard case .waiting=pair.add(2,at:1.25),case .confirmed(2)=pair.add(3,at:1.5) else{
        throw LessonError.message("A canceled first tap must not click when a later tap arrives.")
    }
    var pairLearner=ClosedCaseTapLearner()
    pairLearner.trainsDoubleTaps=true;pairLearner.joltThreshold=softestFirmness
    let training=pairLearner.feed(impacts([0.5,1.3,1.52,2.5,2.74,3.5,3.82]))
    let cadence=training.compactMap{event -> Double? in
        if case .finished(_,let interval)=event{return interval}
        return nil
    }.first
    let counts=training.compactMap{event -> Int? in if case .tap(let agreeing,_,_)=event{return agreeing};return nil}
    guard training.contains(.secondMissing),counts==[1,2,3],direction(training) != nil,
          let cadence,abs(cadence-0.24)<1e-6 else{
        throw LessonError.message("Training must count three completed pairs and learn their median spacing.")
    }
    var quickLearner=ClosedCaseTapLearner()
    quickLearner.trainsDoubleTaps=true;quickLearner.joltThreshold=softestFirmness
    let quickTraining=motion(5){t in
        let elapsed=t-t.rounded(.down)
        if t>0.9 && elapsed<0.005{return (rest+front*0.013,0.8)}
        if t>0.9 && abs(elapsed-0.1)<0.005{return (rest+front*0.008,85)}
        return (rest,t>0.9 && (0.03...0.12).contains(elapsed) ? 75:0.8)
    }
    guard direction(quickLearner.feed(quickTraining)) != nil else{
        throw LessonError.message("Training should count two distinct impacts even when the first leaves the case moving.")
    }
    let slowerPair=impacts([1,1.52])
    guard pairClicks(replay(slowerPair,batch:4,firmness:softestFirmness,learned:true,pairMode:true)).isEmpty,
          pairClicks(replay(slowerPair,batch:4,firmness:softestFirmness,learned:true,pairMode:true,cadence:0.52),cadence:0.52).count==1 else{
        throw LessonError.message("A deliberately trained slower rhythm must drive both impact detection and click pairing.")
    }
    guard taps(replay(small(front*nearMinimum),batch:4,firmness:softestFirmness)).count==1,
          taps(replay(small(front*(softestFirmness*0.8)),batch:4,firmness:softestFirmness)).isEmpty,
          taps(replay(small(sideways*nearMinimum),batch:4,firmness:softestFirmness)).isEmpty,
          direction(learn(tapping([sideways*nearMinimum,sideways*nearMinimum,sideways*nearMinimum]),firmness:softestFirmness)) != nil else{
        throw LessonError.message("The minimum firmness must recognize light, sharp taps in training and pointing.")
    }
    let crosswise=SIMD3(-front.y,front.x,0)/(front.x*front.x+front.y*front.y).squareRoot()
    let slanted=front*0.76+crosswise*(1-0.76*0.76).squareRoot()
    let slantedTraining=front*0.84+crosswise*(1-0.84*0.84).squareRoot()
    let slantedTap=small(slanted*nearMinimum)
    guard taps(replay(slantedTap,batch:4,firmness:softestFirmness,learned:true)).count==1,
          taps(replay(slantedTap,batch:4,firmness:softestFirmness)).isEmpty,
          taps(replay(small(crosswise*nearMinimum),batch:4,firmness:softestFirmness,learned:true)).isEmpty,
          direction(learn(tapping([front*nearMinimum,front*nearMinimum,slantedTraining*nearMinimum]),firmness:softestFirmness)) != nil else{
        throw LessonError.message("Light taps near a trained direction should count without accepting a sideways tap.")
    }
    // Reproduce the size and rotation seen in session diagnostics after training a 460 ms rhythm.
    func lightPairClicks(spacing:Double,second:SIMD3<Double>,between:Double)->[Double]{
        let rows=motion(2){t in
            if abs(t-1)<0.005{return (rest+slanted*0.008,223)}
            if abs(t-1-spacing)<0.005{return (rest+second,261)}
            return (rest,between)
        }
        return pairClicks(replay(rows,batch:4,firmness:softestFirmness,learned:true,pairMode:true,cadence:0.46),cadence:0.46)
    }
    for spacing in [0.10,0.20,0.46]{
        guard lightPairClicks(spacing:spacing,second:slanted*0.0065,between:0.8).count==1 else{
            throw LessonError.message("A trained light double tap with (spacing) s spacing should click once, even when each impact turns the case briefly.")
        }
    }
    let offSide=front*0.76-crosswise*(1-0.76*0.76).squareRoot()
    guard lightPairClicks(spacing:0.20,second:slanted*0.0065,between:60).isEmpty,
          lightPairClicks(spacing:0.20,second:offSide*0.008,between:0.8).isEmpty,
          lightPairClicks(spacing:0.20,second:.zero,between:0.8).isEmpty else{
        throw LessonError.message("Two light samples during a turn, opposed light impacts, and a single tap must not click.")
    }
    let rotatingImpacts=motion(6){t in
        let impact=[1.0,2.5,4.0].contains{abs(t-$0)<0.005}
        return impact ? (rest+sideways*0.05,220):(rest,0.8)
    }
    guard let measuredDirection=direction(learn(rotatingImpacts,firmness:softestFirmness)),
          (measuredDirection*sideways).sum()>0.99 else{
        throw LessonError.message("Three light taps can teach their direction when rotation starts on impact.")
    }
    var learnedDetector=ClosedCaseTapDetector()
    learnedDetector.direction=measuredDirection;learnedDetector.hasLearnedDirection=true;learnedDetector.joltThreshold=softestFirmness
    guard taps(learnedDetector.feed(rotatingImpacts)).count==3,
          taps(learnedDetector.feed(tapping([sideways*0.05],rotation:60).map{row in
              var next=row;next[2]+=10e6;return next
          })).isEmpty else{
        throw LessonError.message("The learned direction must accept steady taps and reject turns already in progress.")
    }
    // At 200 Hz a firm tap rises through the soft size on its way up, and that must not ask for a firmer one.
    let rising=motion(3,period:0.005){t in
        let k=Int(((t-1)/0.005).rounded())
        return (rest+sideways*(k==0 ? 0.15:k==1 ? 0.3:k==2 ? 0.5:0),0.8)
    }
    guard learn(rising) == [.tap(agreeing:1,total:1)] else{throw LessonError.message("A firm tap must count once, without asking for a firmer one.")}
    // A hard tap can start with a small shift the other way and some turning, as recorded in setup.
    func braced(_ size:Double)->[[Double]]{
        motion(3,period:0.005){t in
            let k=Int(((t-1)/0.005).rounded()),near=(0...7).contains(k)
            return (rest+sideways*((0...5).contains(k) ? -size:k==6 ? 0.8:k==7 ? 1.2:0),near ? 40:0.8)
        }
    }
    for size in [0.15,0.25]{
        var learner=ClosedCaseTapLearner()
        guard learner.feed(braced(size)) == [.tap(agreeing:1,total:1)],learner.pushes.count==1,(learner.pushes[0]*sideways).sum()>0 else{
            throw LessonError.message("A hard tap after a shift of \(size) g must count once, along the finger's push.")
        }
    }
    var detail="synthetic stillness, tap, quick taps, learning, turn, moving jolt, gaps, ordering and refractory at 50 and 200 Hz, with and without short gaps"
    if let fixtures {
        let segments=try loadClosedCaseTapFixtures(fixtures)
        for (firmness,learned) in [(lightFirmness,false),(ClosedCaseTapDetector.veryLightJolt,false),(softestFirmness,false),(softestFirmness,true)]{
            var held=0,falseClicks:[String]=[]
            for segment in segments{
                let events=replay(segment.rows,batch:5,firmness:firmness,learned:learned)
                guard balanced(events) else{throw LessonError.message("\(segment.name): a held pointer was never released.")}
                // Open-lid taps push another way. Clicks are also off while the lid closes.
                if segment.name.hasPrefix("tap") || segment.name=="lidclose"{continue}
                if segment.name=="held"{held=taps(events).count}
                else if !taps(events).isEmpty{falseClicks.append(segment.name)}
            }
            guard falseClicks.isEmpty else{throw LessonError.message("Recorded handling clicked at \(firmness) g: \(falseClicks.joined(separator:", ")).")}
            // 15 soft taps on the closed case in the hand; the last is followed at once by movement and may be missed.
            guard (14...15).contains(held) else{throw LessonError.message("\(held) of 15 recorded hand-held taps clicked at \(firmness) g; at least 14 must.")}
        }
        for segment in segments where !segment.name.hasPrefix("tap") && segment.name != "lidclose" && segment.name != "held"{
            for cadence in [0.24,0.46]{
                let events=replay(segment.rows,batch:5,firmness:softestFirmness,learned:true,pairMode:true,cadence:cadence)
                guard pairClicks(events,cadence:cadence).isEmpty else{throw LessonError.message("Recorded handling generated a double tap: \(segment.name) at \(cadence) s cadence.")}
            }
        }
        let noTapCount=segments.filter{!$0.name.hasPrefix("tap") && $0.name != "held" && $0.name != "lidclose"}.count
        detail+="; at least 14 of 15 recorded taps clicked and no clicks in \(noTapCount) handling and pointing segments at 0.08, 0.03 and 0.01 g"
    }
    print("PASS: closed-case tap detection, \(detail)")
}
