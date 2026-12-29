import CellUse
import Testing

@Test func noiseFloorResetsAndThresholdStaysReachable() {
    var policy = VoiceActivityPolicy()
    // Simulate a gradually louder room pushing the floor up.
    for _ in 0..<5000 { policy.adapt(rms: policy.noiseFloor * 3) }
    #expect(policy.startThreshold <= 0.045)
    // Quiet speech at arm's length (~0.05 RMS) must still trigger.
    #expect(policy.isLoud(rms: 0.05))
    policy.reset()
    #expect(policy.noiseFloor == 0.002)
    #expect(policy.isLoud(rms: 0.01))
}

@Test func floorFallsFastInQuietRoom() {
    var policy = VoiceActivityPolicy()
    for _ in 0..<2000 { policy.adapt(rms: policy.noiseFloor * 3) }
    let raised = policy.noiseFloor
    for _ in 0..<100 { policy.adapt(rms: 0.001) }
    #expect(policy.noiseFloor < raised / 2)
}

@Test func speechDoesNotRaiseFloor() {
    var policy = VoiceActivityPolicy()
    let before = policy.noiseFloor
    for _ in 0..<100 { policy.adapt(rms: 0.2) }
    #expect(policy.noiseFloor == before)
}
