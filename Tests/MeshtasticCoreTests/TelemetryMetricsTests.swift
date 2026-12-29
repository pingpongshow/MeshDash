import Foundation
import MeshtasticProtobufs
import Testing
@testable import MeshtasticCore

struct TelemetryMetricsTests {
    private let time = Date(timeIntervalSince1970: 1_787_854_800)

    @Test func finiteValuesAreKept() throws {
        var metrics = EnvironmentMetrics()
        metrics.temperature = 21.5
        metrics.relativeHumidity = 44
        var telemetry = Telemetry()
        telemetry.time = 1_787_854_800
        telemetry.environmentMetrics = metrics

        let sample = try #require(TelemetryMetrics.sample(from: telemetry, nodeNum: 7, fallbackTime: .distantPast))
        #expect(sample.kind == .environment)
        #expect(sample.time == time)
        #expect(sample.metrics == ["temperature": 21.5, "relativeHumidity": 44])
    }

    /// A faulty sensor reports NaN or infinity. Those values cannot be stored
    /// as JSON, so they must not make it into a sample.
    @Test func nonFiniteValuesAreDropped() throws {
        var metrics = EnvironmentMetrics()
        metrics.temperature = .nan
        metrics.relativeHumidity = .infinity
        metrics.barometricPressure = -.infinity
        metrics.lux = 120
        var telemetry = Telemetry()
        telemetry.environmentMetrics = metrics

        let sample = try #require(TelemetryMetrics.sample(from: telemetry, nodeNum: 7, fallbackTime: time))
        #expect(sample.metrics == ["lux": 120])
        #expect(sample.time == time)
        #expect(JSONSerialization.isValidJSONObject(sample.metrics))
    }

    @Test func aReadingWithOnlyNonFiniteValuesIsNoSample() {
        var metrics = DeviceMetrics()
        metrics.voltage = .nan
        metrics.channelUtilization = .infinity
        var telemetry = Telemetry()
        telemetry.deviceMetrics = metrics
        #expect(TelemetryMetrics.sample(from: telemetry, nodeNum: 7, fallbackTime: time) == nil)
    }

    @Test func anEmptyTelemetryIsARequestNotASample() {
        #expect(TelemetryMetrics.sample(from: Telemetry(), nodeNum: 7, fallbackTime: time) == nil)
    }
}
