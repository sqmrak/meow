// the cpu schedules ios devices without depending on a concrete soc
protocol DeviceEventHandler: AnyObject {
    func deviceEventDue(at virtualTime: UInt64)
}
